#ifndef TKY_UI_LAYOUT_BRIDGE_H
#define TKY_UI_LAYOUT_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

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

/* ---- Taffy Layout C-ABI ---- */

int64_t tky_ui_layout_create(void);
int64_t tky_ui_layout_destroy(int64_t handle);

/**
 * Style slab schema (int64_t elements, trailing slots optional):
 *   [0]  display          (0=Flex, 1=Grid, 2=Block, 3=None; default 0)
 *   [1]  flex_direction   (0=Row, 1=Column, 2=RowReverse, 3=ColumnReverse; default 0)
 *   [2]  flex_wrap        (0=NoWrap, 1=Wrap, 2=WrapReverse; default 0)
 *   [3]  justify_content  (0=Start, 1=End, 2=Center, 3=SpaceBetween, 4=SpaceAround, 5=SpaceEvenly, -1=Auto; default -1)
 *   [4]  align_items      (0=Start, 1=End, 2=Center, 3=Stretch, 4=Baseline, -1=Auto; default -1)
 *   [5]  width_mode       (0=Auto, 1=Px, 2=Percent[0..100]; default 0)
 *   [6]  width_val        (default 0)
 *   [7]  height_mode      (0=Auto, 1=Px, 2=Percent[0..100]; default 0)
 *   [8]  height_val       (default 0)
 *   [9]  min_w            (-1=Auto, >=0 px; default -1)
 *   [10] min_h            (-1=Auto, >=0 px; default -1)
 *   [11] max_w            (-1=Auto, >=0 px; default -1)
 *   [12] max_h            (-1=Auto, >=0 px; default -1)
 *   [13] flex_grow_milli  (>=0, divided by 1000.0; default 0)
 *   [14] flex_shrink_milli (>=0, divided by 1000.0; default 1000)
 *   [15] pad_top          (>=0 px; default 0)
 *   [16] pad_right        (>=0 px; default 0)
 *   [17] pad_bottom       (>=0 px; default 0)
 *   [18] pad_left         (>=0 px; default 0)
 *   [19] margin_top       (px, signed; default 0)
 *   [20] margin_right     (px, signed; default 0)
 *   [21] margin_bottom    (px, signed; default 0)
 *   [22] margin_left      (px, signed; default 0)
 *   [23] gap_x            (>=0 px; default 0)
 *   [24] gap_y            (>=0 px; default 0)
 *   [25] grid_cols        (>0 creates equal 1fr columns; default 0)
 *   [26] grid_rows        (>0 creates row tracks; default 0)
 *   [27] grid_row_px      (>0 uses fixed length(px) row track, else 1fr; default 0)
 *   [28] grid_col_span    (>1 uses span(n); default 0)
 *   [29] grid_row_span    (>1 uses span(n); default 0)
 *
 * Returns sequential 0-based node index, or -1 on error.
 */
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

/* ---- Raster & Pure-Rust PNG C-ABI ---- */

int64_t tky_ui_raster_create(int64_t width, int64_t height);
int64_t tky_ui_raster_destroy(int64_t handle);
int64_t tky_ui_raster_clear(int64_t handle, int64_t rgba);
int64_t tky_ui_raster_fill_rect(int64_t handle, const TkyUiSlabHeader* rect_slab);
int64_t tky_ui_raster_draw_text_box(int64_t handle, const TkyUiSlabHeader* box_slab, const char* text);
int64_t tky_ui_raster_blit_rgba_slab(int64_t handle, const TkyUiSlabHeader* rgba_slab);
int64_t tky_ui_raster_get_pixel(int64_t handle, int64_t x, int64_t y);
int64_t tky_ui_raster_checksum(int64_t handle);
/* Copy before the next png_bin call on this thread or thread exit. */
int32_t tky_ui_raster_png_bin(int64_t handle, const uint8_t **out, size_t *len);
int64_t tky_ui_raster_encode_png(int64_t handle);
int64_t tky_ui_raster_png_byte_at(int64_t handle, int64_t index);
int64_t tky_ui_raster_write_png(int64_t handle, const char* path);
int64_t tky_ui_raster_active_handles(void);

/* ---- Icon Resizer C-ABI ---- */

int64_t tky_ui_icon_resize_rgba(
    int64_t src_w,
    int64_t src_h,
    const TkyUiSlabHeader* rgba_slab,
    int64_t dst_w,
    int64_t dst_h
);
int64_t tky_ui_icon_resize_png(
    const char* src_path,
    int64_t dst_w,
    int64_t dst_h,
    const char* dst_path
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_UI_LAYOUT_BRIDGE_H */
