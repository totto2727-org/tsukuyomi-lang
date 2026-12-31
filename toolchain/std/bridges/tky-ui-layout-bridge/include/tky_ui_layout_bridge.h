#ifndef TKY_UI_LAYOUT_BRIDGE_H
#define TKY_UI_LAYOUT_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef TKY_UI_SLAB_HEADER_DEFINED
#define TKY_UI_SLAB_HEADER_DEFINED

/**
 * ABI-compatible mirror of TkyObjHeader from crates/tky-runtime/csrc/tky_rt.h.
 */
typedef struct TkyUiObjHeader {
    uint64_t rc;
    uint32_t kind;
    uint32_t tag;
    const void* drop_fn;
} TkyUiObjHeader;

/**
 * ABI-compatible 64-byte aligned mirror of the IBSL v1 TkySlab header from
 * crates/tky-runtime/csrc/tky_rt.h. The int64_t payload starts immediately at
 * byte offset 64: `(const int64_t*)(hdr + 1)`.
 */
typedef struct TkyUiSlabHeader {
#if defined(__cplusplus)
    alignas(64) TkyUiObjHeader hdr;
#else
    _Alignas(64) TkyUiObjHeader hdr;
#endif
    uint8_t magic[4];
    uint32_t version;
    uint64_t len;
    uint64_t elem_size;
    uint8_t pad[16];
} TkyUiSlabHeader;

#if defined(__cplusplus)
static_assert(sizeof(TkyUiObjHeader) == 24, "TkyUiObjHeader must be 24 bytes");
static_assert(sizeof(TkyUiSlabHeader) == 64, "IBSL v1 header must be 64 bytes");
static_assert(alignof(TkyUiSlabHeader) == 64, "IBSL v1 header must be 64-byte aligned");
#else
_Static_assert(sizeof(TkyUiObjHeader) == 24, "TkyUiObjHeader must be 24 bytes");
_Static_assert(sizeof(TkyUiSlabHeader) == 64, "IBSL v1 header must be 64 bytes");
_Static_assert(_Alignof(TkyUiSlabHeader) == 64, "IBSL v1 header must be 64-byte aligned");
#endif

#endif /* TKY_UI_SLAB_HEADER_DEFINED */

/* ---- Taffy Layout C-ABI ---- */

int64_t tky_ui_layout_create(void);
int64_t tky_ui_layout_destroy(int64_t handle);
int64_t tky_ui_layout_add_node(int64_t handle, const TkyUiSlabHeader* style_slab);
int64_t tky_ui_layout_set_children(int64_t handle, int64_t parent_idx, const TkyUiSlabHeader* children_slab);
int64_t tky_ui_layout_compute(int64_t handle, int64_t root_idx, int64_t avail_w, int64_t avail_h);
int64_t tky_ui_layout_get_x(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_get_y(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_get_width(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_get_height(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_get_rel_x(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_get_rel_y(int64_t handle, int64_t node_idx);
int64_t tky_ui_layout_active_handles(void);

#ifdef __cplusplus
}
#endif

#endif /* TKY_UI_LAYOUT_BRIDGE_H */
