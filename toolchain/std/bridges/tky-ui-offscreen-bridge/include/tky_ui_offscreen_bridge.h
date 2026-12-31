#ifndef TKY_UI_OFFSCREEN_BRIDGE_H
#define TKY_UI_OFFSCREEN_BRIDGE_H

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

/* ---- Stateless Offscreen Core C-ABI (tky-offscreen-core) ---- */
/* Copy returned string or buffer before the next offscreen call on this thread. */

const char* tky_ui_offscreen_render_canvas_hex(
    int64_t width,
    int64_t height,
    int64_t scale_milli,
    int64_t fmt_code,
    const char* ops_hex,
    const char* slots_csv
);
const char* tky_ui_offscreen_render_svg_hex(
    int64_t width,
    int64_t height,
    int64_t scale_milli,
    int64_t fmt_code,
    const char* svg,
    const char* fonts_csv
);
const char* tky_ui_offscreen_decode_image_hex(const char* input_hex);
const char* tky_ui_offscreen_encode_image_hex(
    int64_t width,
    int64_t height,
    int64_t src_fmt,
    int64_t dst_fmt,
    const char* input_hex
);
const char* tky_ui_offscreen_resize_image_hex(
    int64_t src_w,
    int64_t src_h,
    int64_t dst_w,
    int64_t dst_h,
    int64_t fmt_code,
    const char* input_hex
);

int32_t tky_ui_offscreen_render_svg_png_bin(
    const char* svg,
    int64_t width,
    int64_t height,
    const uint8_t** out,
    size_t* len
);
int64_t tky_ui_offscreen_render_svg_checksum(
    const char* svg,
    int64_t width,
    int64_t height
);
int32_t tky_ui_offscreen_encode_rgba_slab_png_bin(
    int64_t width,
    int64_t height,
    const TkyUiSlabHeader* rgba_slab,
    const uint8_t** out,
    size_t* len
);
int32_t tky_ui_icon_resize_rgba_bin(
    int64_t src_w,
    int64_t src_h,
    const TkyUiSlabHeader* rgba_slab,
    int64_t dst_w,
    int64_t dst_h,
    const uint8_t** out,
    size_t* len
);
int64_t tky_ui_offscreen_write_rgba_png(
    int64_t width,
    int64_t height,
    const uint8_t* rgba_ptr,
    size_t rgba_len,
    const char* dst_path
);
int64_t tky_ui_icon_resize_png(
    const char* src_path,
    int64_t dst_w,
    int64_t dst_h,
    const char* dst_path
);

int32_t tky_ui_offscreen_render_svg_rgba_buf(
    const uint8_t* svg_ptr,
    size_t svg_len,
    uint32_t width,
    uint32_t height,
    double scale,
    const uint8_t* fonts_pack_ptr,
    size_t fonts_pack_len,
    const uint8_t** out_rgba,
    size_t* out_len,
    uint32_t* out_px_w,
    uint32_t* out_px_h
);
int32_t tky_ui_offscreen_render_canvas_rgba_buf(
    uint32_t width,
    uint32_t height,
    double scale,
    const uint8_t* ops_ptr,
    size_t ops_len,
    const double* slots_ptr,
    size_t slots_len,
    const uint8_t** out_rgba,
    size_t* out_len,
    uint32_t* out_px_w,
    uint32_t* out_px_h
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_UI_OFFSCREEN_BRIDGE_H */
