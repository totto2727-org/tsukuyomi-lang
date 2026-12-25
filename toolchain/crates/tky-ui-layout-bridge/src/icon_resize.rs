use core::ffi::c_char;
use std::fs;
use std::path::Path;

use crate::raster::{insert_rgba_canvas, write_atomic};
use crate::{read_c_str, read_i64_slab, TkyUiSlabHeader};

const ERR_INVALID: i64 = -1;
const MIN_DIM: u32 = 1;
const MAX_DIM: u32 = 8192;
fn within_pixel_budget(width: u32, height: u32) -> bool {
    u64::from(width) * u64::from(height) <= 4 * 1024 * 1024
}

fn valid_dim_i64(v: i64) -> Option<u32> {
    if !(i64::from(MIN_DIM)..=i64::from(MAX_DIM)).contains(&v) {
        return None;
    }
    u32::try_from(v).ok()
}

use crate::raster::encode_png;
use fast_image_resize::{
    images::{Image, ImageRef},
    FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer,
};

fn resize_rgba_premultiplied(sw: u32, sh: u32, rgba: &[u8], dw: u32, dh: u32) -> Option<Vec<u8>> {
    if !within_pixel_budget(dw, dh) || !within_pixel_budget(dw, sh) || !within_pixel_budget(sw, dh)
    {
        return None;
    }
    let src = ImageRef::new(sw, sh, rgba, PixelType::U8x4).ok()?;
    let mut dst = Image::new(dw, dh, PixelType::U8x4);
    let opts = ResizeOptions::new()
        .resize_alg(ResizeAlg::Convolution(FilterType::Lanczos3))
        .use_alpha(true);
    Resizer::new().resize(&src, &mut dst, &opts).ok()?;
    Some(dst.into_vec())
}

fn decode(bytes: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    let mut reader = image::ImageReader::new(std::io::Cursor::new(bytes))
        .with_guessed_format()
        .ok()?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(MAX_DIM);
    limits.max_image_height = Some(MAX_DIM);
    reader.limits(limits);
    let decoder = reader.into_decoder().ok()?;
    let (w, h) = image::ImageDecoder::dimensions(&decoder);
    if !within_pixel_budget(w, h) {
        return None;
    }
    Some((
        w,
        h,
        image::DynamicImage::from_decoder(decoder)
            .ok()?
            .into_rgba8()
            .into_raw(),
    ))
}
/// Resize an IBSL v1 `i64` slab of packed `0xRRGGBBAA` pixels (`src_w * src_h`) to
/// `dst_w` x `dst_h` using premultiplied-alpha Lanczos3 resampling, returning a new
/// raster canvas handle (`>= 1`) or `-1` on invalid input.
///
/// # Safety
/// If `rgba_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_icon_resize_rgba(
    src_w: i64,
    src_h: i64,
    rgba_slab: *const TkyUiSlabHeader,
    dst_w: i64,
    dst_h: i64,
) -> i64 {
    let (Some(sw), Some(sh), Some(dw), Some(dh)) = (
        valid_dim_i64(src_w),
        valid_dim_i64(src_h),
        valid_dim_i64(dst_w),
        valid_dim_i64(dst_h),
    ) else {
        return ERR_INVALID;
    };
    if !within_pixel_budget(sw, sh) || !within_pixel_budget(dw, sh) || !within_pixel_budget(dw, dh)
    {
        return ERR_INVALID;
    }
    let Some(raw) = read_i64_slab(rgba_slab) else {
        return ERR_INVALID;
    };
    let Some(expected_pixels) = (sw as usize).checked_mul(sh as usize) else {
        return ERR_INVALID;
    };
    if raw.len() != expected_pixels {
        return ERR_INVALID;
    }
    let Some(byte_len) = expected_pixels.checked_mul(4) else {
        return ERR_INVALID;
    };
    let mut src_rgba = Vec::with_capacity(byte_len);
    for &packed in raw {
        let Ok(bits) = u32::try_from(packed) else {
            return ERR_INVALID;
        };
        src_rgba.extend_from_slice(&bits.to_be_bytes());
    }
    let Some(resized) = resize_rgba_premultiplied(sw, sh, &src_rgba, dw, dh) else {
        return ERR_INVALID;
    };
    insert_rgba_canvas(dw, dh, resized).unwrap_or(ERR_INVALID)
}

/// Decode `src_path` by file signature, resize to `dst_w` x `dst_h` with
/// premultiplied-alpha Lanczos3 resampling, and write atomically to `dst_path`.
/// Returns output PNG byte length, or `-1` on error.
///
/// # Safety
/// If `src_path` or `dst_path` is non-null, it must point to a valid NUL-terminated
/// C string for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_icon_resize_png(
    src_path: *const c_char,
    dst_w: i64,
    dst_h: i64,
    dst_path: *const c_char,
) -> i64 {
    let (Some(dw), Some(dh)) = (valid_dim_i64(dst_w), valid_dim_i64(dst_h)) else {
        return ERR_INVALID;
    };
    if !within_pixel_budget(dw, dh) {
        return ERR_INVALID;
    }
    let (Some(src), Some(dst)) = (read_c_str(src_path), read_c_str(dst_path)) else {
        return ERR_INVALID;
    };
    if src.is_empty() || dst.is_empty() {
        return ERR_INVALID;
    }
    let Ok(input_bytes) = fs::read(Path::new(src)) else {
        return ERR_INVALID;
    };
    let Some((sw, sh, src_rgba)) = decode(&input_bytes) else {
        return ERR_INVALID;
    };
    let Some(resized) = resize_rgba_premultiplied(sw, sh, &src_rgba, dw, dh) else {
        return ERR_INVALID;
    };
    let Some(png) = encode_png(dw, dh, &resized) else {
        return ERR_INVALID;
    };
    if write_atomic(Path::new(dst), &png).is_none() {
        return ERR_INVALID;
    }
    i64::try_from(png.len()).unwrap_or(ERR_INVALID)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::raster::{
        tky_ui_raster_active_handles, tky_ui_raster_blit_rgba_slab, tky_ui_raster_create,
        tky_ui_raster_destroy, tky_ui_raster_get_pixel, tky_ui_raster_write_png,
    };
    use crate::test_support::{handle_test_guard, TestSlab};
    use std::ffi::CString;

    #[test]
    fn bounds_source_output_and_horizontal_pass() {
        assert!(within_pixel_budget(2048, 2048));
        assert!(!within_pixel_budget(8192, 8192));
        assert!(resize_rgba_premultiplied(1, 1, &[0; 4], 8192, 8192).is_none());
        assert!(resize_rgba_premultiplied(1, 8192, &[0; 32768], 8192, 1).is_none());
    }

    fn white_disc_rgba(size: u32, radius: f32) -> Vec<u8> {
        let mut rgba = vec![0u8; (size * size * 4) as usize];
        let center = (size as f32 - 1.0) * 0.5;
        for y in 0..size {
            for x in 0..size {
                let dx = x as f32 - center;
                let dy = y as f32 - center;
                let d = (dx * dx + dy * dy).sqrt();
                let a = (radius - d).clamp(0.0, 1.0);
                let i = ((y * size + x) * 4) as usize;
                let c = if a > 0.0 { 255u8 } else { 0u8 };
                rgba[i] = c;
                rgba[i + 1] = c;
                rgba[i + 2] = c;
                rgba[i + 3] = (a * 255.0) as u8;
            }
        }
        rgba
    }

    #[test]
    fn edges_of_a_white_tile_stay_white() {
        let src = white_disc_rgba(256, 100.0);
        let Some(out) = resize_rgba_premultiplied(256, 256, &src, 32, 32) else {
            panic!("resize should succeed");
        };
        assert_eq!(out.len(), 32 * 32 * 4);
        let mut edges = 0usize;
        for p in out.chunks_exact(4) {
            if p[3] > 8 && p[3] < 247 {
                edges += 1;
                assert!(
                    p[0] >= 250 && p[1] >= 250 && p[2] >= 250,
                    "dark edge pixel {p:?}"
                );
            }
        }
        assert!(edges > 0);
    }

    #[test]
    fn c_abi_icon_resize_rgba_preserves_white_edges_and_releases_handle() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_raster_active_handles() };
        let src_bytes = white_disc_rgba(64, 24.0);
        let packed: Vec<i64> = src_bytes
            .chunks_exact(4)
            .map(|p| {
                (i64::from(p[0]) << 24)
                    | (i64::from(p[1]) << 16)
                    | (i64::from(p[2]) << 8)
                    | i64::from(p[3])
            })
            .collect();
        let slab = TestSlab::new_i64(&packed);

        unsafe {
            assert_eq!(tky_ui_icon_resize_rgba(0, 64, slab.as_ptr(), 16, 16), -1);
            assert_eq!(
                tky_ui_icon_resize_rgba(64, 64, core::ptr::null(), 16, 16),
                -1
            );
            let h = tky_ui_icon_resize_rgba(64, 64, slab.as_ptr(), 16, 16);
            assert!(h >= 1);
            let mut edges = 0usize;
            for y in 0..16 {
                for x in 0..16 {
                    let px = tky_ui_raster_get_pixel(h, x, y);
                    assert!(px >= 0);
                    let r = (px >> 24) & 0xFF;
                    let g = (px >> 16) & 0xFF;
                    let b = (px >> 8) & 0xFF;
                    let a = px & 0xFF;
                    if a > 8 && a < 247 {
                        edges += 1;
                        assert!(r >= 250 && g >= 250 && b >= 250, "dark edge px={px:#x}");
                    }
                }
            }
            assert!(edges > 0);
            assert_eq!(tky_ui_raster_destroy(h), 0);
            assert_eq!(tky_ui_raster_active_handles(), before);
        }
    }

    #[test]
    fn c_abi_icon_resize_png_roundtrip_and_dark_fringe() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_raster_active_handles() };
        let src_bytes = white_disc_rgba(64, 24.0);
        let packed: Vec<i64> = src_bytes
            .chunks_exact(4)
            .map(|p| {
                (i64::from(p[0]) << 24)
                    | (i64::from(p[1]) << 16)
                    | (i64::from(p[2]) << 8)
                    | i64::from(p[3])
            })
            .collect();
        let slab = TestSlab::new_i64(&packed);

        let src_path =
            std::env::temp_dir().join(format!("tky_icon_src_{}.png", std::process::id()));
        let dst_path =
            std::env::temp_dir().join(format!("tky_icon_dst_{}.png", std::process::id()));
        let Ok(c_src) = CString::new(src_path.to_string_lossy().into_owned()) else {
            panic!("CString src failed");
        };
        let Ok(c_dst) = CString::new(dst_path.to_string_lossy().into_owned()) else {
            panic!("CString dst failed");
        };

        unsafe {
            let h = tky_ui_raster_create(64, 64);
            assert!(h >= 1);
            assert_eq!(tky_ui_raster_blit_rgba_slab(h, slab.as_ptr()), 0);
            assert!(tky_ui_raster_write_png(h, c_src.as_ptr()) > 0);
            assert_eq!(tky_ui_raster_destroy(h), 0);

            assert_eq!(
                tky_ui_icon_resize_png(core::ptr::null(), 16, 16, c_dst.as_ptr()),
                -1
            );
            let out_len = tky_ui_icon_resize_png(c_src.as_ptr(), 16, 16, c_dst.as_ptr());
            assert!(out_len > 33);

            let Ok(disk) = fs::read(&dst_path) else {
                panic!("failed reading resized PNG");
            };
            assert_eq!(disk.len() as i64, out_len);
            let Some((w, hh, decoded)) = decode(&disk) else {
                panic!("failed decoding resized PNG");
            };
            assert_eq!((w, hh), (16, 16));
            let mut edges = 0usize;
            for p in decoded.chunks_exact(4) {
                if p[3] > 8 && p[3] < 247 {
                    edges += 1;
                    assert!(
                        p[0] >= 250 && p[1] >= 250 && p[2] >= 250,
                        "dark fringe after PNG roundtrip: {p:?}"
                    );
                }
            }
            assert!(edges > 0);
            let _ = fs::remove_file(&src_path);
            let _ = fs::remove_file(&dst_path);
            assert_eq!(tky_ui_raster_active_handles(), before);
        }
    }

    #[test]
    fn resize_rejects_invalid_buffers_and_paths() {
        let invalid = TestSlab::new_i64(&[-1]);
        unsafe {
            let null = std::ptr::null();
            for result in [
                tky_ui_icon_resize_rgba(0, 1, invalid.as_ptr(), 1, 1),
                tky_ui_icon_resize_rgba(1, 1, std::ptr::null(), 1, 1),
                tky_ui_icon_resize_rgba(2, 1, invalid.as_ptr(), 1, 1),
                tky_ui_icon_resize_rgba(1, 1, invalid.as_ptr(), 1, 1),
                tky_ui_icon_resize_png(null, 0, 1, null),
                tky_ui_icon_resize_png(null, 1, 1, null),
                tky_ui_icon_resize_png(c"".as_ptr(), 1, 1, c"".as_ptr()),
            ] {
                assert_eq!(result, ERR_INVALID);
            }
        }
    }

    #[test]
    fn formats_are_detected_by_signature() {
        use image::ImageFormat::*;
        let img = image::DynamicImage::new_rgb8(32, 32);
        for format in [Png, Jpeg, WebP, Gif, Bmp, Ico] {
            let mut buf = std::io::Cursor::new(Vec::new());
            if format == Ico {
                image::DynamicImage::new_rgba8(32, 32)
                    .write_to(&mut buf, format)
                    .unwrap();
            } else {
                img.write_to(&mut buf, format).unwrap();
            }
            let (w, h, pixels) = decode(buf.get_ref()).unwrap_or_else(|| panic!("{format:?}"));
            assert_eq!((w, h, pixels.len()), (32, 32, 4096));
        }
        assert!(decode(b"invalid").is_none());
        assert!(encode_png(32, 32, &[0; 4096]).unwrap().len() < 512);
    }
}
