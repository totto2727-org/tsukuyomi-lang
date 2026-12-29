//! Standalone panic-guarded stateless C-ABI staticlib bridge delegating SVG,
//! `TCNV v1` `CanvasOp`, multi-format image codecs, and Lanczos3 icon resizing
//! to `tky-offscreen-core`.
//!
//! Zero Taffy layout symbols, zero handle tables, zero duplicated rendering or
//! codec logic, zero bitmap fonts.

use core::ffi::{c_char, c_void, CStr};
use core::sync::atomic::{AtomicU64, Ordering};
use std::cell::RefCell;
use std::ffi::CString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

use tky_offscreen_core::{
    canvas::render_canvas_ops_rgba,
    codec,
    envelope::{
        decode_hex, format_err_envelope, format_ok_envelope, parse_fonts_hex_csv, parse_slots_csv,
        unpack_fonts_table,
    },
    fnv1a_checksum_63, format_rgba_output,
    svg::render_svg_rgba_scaled,
    ImageFormatKind, OutputFormat, RgbaImage,
};

const IBSL_MAGIC: [u8; 4] = *b"IBSL";
const IBSL_VERSION: u32 = 1;
const IBSL_ELEM_SIZE_I64: u64 = 8;

const ERR_INVALID: i64 = -1;
static TMP_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

/// ABI-compatible mirror of `TkyObjHeader` from `crates/tky-runtime/csrc/tky_rt.h`.
#[repr(C)]
pub struct TkyUiObjHeader {
    rc: u64,
    kind: u32,
    tag: u32,
    drop_fn: *const c_void,
}

/// ABI-compatible 64-byte aligned mirror of the IBSL v1 `TkySlab` header from
/// `crates/tky-runtime/csrc/tky_rt.h`.
#[repr(C, align(64))]
pub struct TkyUiSlabHeader {
    hdr: TkyUiObjHeader,
    magic: [u8; 4],
    version: u32,
    len: u64,
    elem_size: u64,
    pad: [u8; 16],
}

const _: () = assert!(core::mem::size_of::<TkyUiObjHeader>() == 24);
const _: () = assert!(core::mem::size_of::<TkyUiSlabHeader>() == 64);
const _: () = assert!(core::mem::align_of::<TkyUiSlabHeader>() == 64);

/// Validate an IBSL v1 `i64` slab pointer and return a borrowed slice over its payload.
///
/// # Safety
/// If `ptr` is non-null, it must point to a valid, initialized [`TkyUiSlabHeader`]
/// immediately followed by `hdr.len` initialized `i64` elements that remain alive
/// and unmodified for lifetime `'a`.
unsafe fn read_i64_slab<'a>(ptr: *const TkyUiSlabHeader) -> Option<&'a [i64]> {
    if ptr.is_null() {
        return None;
    }
    if !(ptr as usize).is_multiple_of(core::mem::align_of::<TkyUiSlabHeader>()) {
        return None;
    }
    let header = unsafe { &*ptr };
    if header.magic != IBSL_MAGIC
        || header.version != IBSL_VERSION
        || header.elem_size != IBSL_ELEM_SIZE_I64
    {
        return None;
    }
    let len = usize::try_from(header.len).ok()?;
    let byte_len = len.checked_mul(core::mem::size_of::<i64>())?;
    if byte_len > isize::MAX as usize {
        return None;
    }
    if len == 0 {
        return Some(&[]);
    }
    let data_ptr = unsafe { ptr.add(1) } as *const i64;
    Some(unsafe { core::slice::from_raw_parts(data_ptr, len) })
}

thread_local! {
    static LAST_STR: RefCell<CString> = RefCell::new(CString::new("").unwrap_or_default());
    static LAST_BIN: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

fn store_str(s: String) -> *const c_char {
    let clean = s.replace('\0', "?");
    let cstr = CString::new(clean).unwrap_or_else(|_| CString::new("ERR:nul").unwrap_or_default());
    LAST_STR.with_borrow_mut(|slot| {
        *slot = cstr;
        slot.as_ptr()
    })
}

fn store_bin(bytes: Vec<u8>, out: *mut *const u8, len: *mut usize) -> i32 {
    if out.is_null() || len.is_null() {
        return -1;
    }
    LAST_BIN.with_borrow_mut(|slot| {
        *slot = bytes;
        unsafe {
            out.write(slot.as_ptr());
            len.write(slot.len());
        }
    });
    0
}

fn clear_bin(out: *mut *const u8, len: *mut usize) {
    if !out.is_null() {
        unsafe { out.write(core::ptr::null()) };
    }
    if !len.is_null() {
        unsafe { len.write(0) };
    }
}

fn clear_rgba_out(
    out_rgba: *mut *const u8,
    out_len: *mut usize,
    out_px_w: *mut u32,
    out_px_h: *mut u32,
) {
    clear_bin(out_rgba, out_len);
    if !out_px_w.is_null() {
        unsafe { out_px_w.write(0) };
    }
    if !out_px_h.is_null() {
        unsafe { out_px_h.write(0) };
    }
}

unsafe fn read_c_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

unsafe fn read_slice<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return None;
    }
    Some(unsafe { core::slice::from_raw_parts(ptr, len) })
}

unsafe fn read_f64_slice<'a>(ptr: *const f64, len: usize) -> Option<&'a [f64]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() || !(ptr as usize).is_multiple_of(core::mem::align_of::<f64>()) {
        return None;
    }
    if !len
        .checked_mul(core::mem::size_of::<f64>())
        .is_some_and(|b| b <= isize::MAX as usize)
    {
        return None;
    }
    Some(unsafe { core::slice::from_raw_parts(ptr, len) })
}

fn i64_to_u32(v: i64) -> Result<u32, String> {
    u32::try_from(v).map_err(|_| format!("invalid u32 value: {v}"))
}

fn slab_to_rgba(w: i64, h: i64, rgba_slab: *const TkyUiSlabHeader) -> Option<RgbaImage> {
    let sw = u32::try_from(w).ok()?;
    let sh = u32::try_from(h).ok()?;
    let raw = unsafe { read_i64_slab(rgba_slab)? };
    let expected = (sw as usize).checked_mul(sh as usize)?;
    if raw.len() != expected {
        return None;
    }
    let mut bytes = Vec::with_capacity(expected.checked_mul(4)?);
    for &packed in raw {
        let bits = u32::try_from(packed).ok()?;
        bytes.extend_from_slice(&bits.to_be_bytes());
    }
    RgbaImage::new(sw, sh, bytes).ok()
}

fn temp_sibling_path(target: &Path) -> PathBuf {
    use std::collections::hash_map::RandomState;
    use std::hash::BuildHasher;
    use std::time::{SystemTime, UNIX_EPOCH};

    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let file_name = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("output.png");
    let seq = TMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let rand = RandomState::new().hash_one((pid, seq, nanos));
    parent.join(format!(".{file_name}.tmp.{pid}.{seq}.{rand:016x}"))
}

const MAX_TEMP_CREATE_ATTEMPTS: usize = 16;

fn write_atomic_with_candidate(
    target: &Path,
    bytes: &[u8],
    mut next_tmp: impl FnMut(&Path) -> PathBuf,
) -> Option<()> {
    let mut created: Option<(PathBuf, std::fs::File)> = None;
    for _ in 0..MAX_TEMP_CREATE_ATTEMPTS {
        let tmp_path = next_tmp(target);
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)
        {
            Ok(file) => {
                created = Some((tmp_path, file));
                break;
            }
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return None,
        }
    }
    let (tmp_path, mut file) = created?;
    let write_res = file.write_all(bytes).and_then(|()| file.flush());
    drop(file);
    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
        return None;
    }
    if fs::rename(&tmp_path, target).is_err() {
        let _ = fs::remove_file(&tmp_path);
        return None;
    }
    Some(())
}

fn write_atomic(target: &Path, bytes: &[u8]) -> Option<()> {
    write_atomic_with_candidate(target, bytes, temp_sibling_path)
}

fn wrap_envelope(f: impl FnOnce() -> Result<String, String>) -> *const c_char {
    let res = catch_unwind(AssertUnwindSafe(f))
        .unwrap_or_else(|_| Err(String::from("internal panic in tky-ui-offscreen-bridge")));
    match res {
        Ok(ok) => store_str(ok),
        Err(msg) => store_str(format_err_envelope(&msg)),
    }
}

fn scale_from_milli(scale_milli: i64) -> Result<f64, String> {
    if scale_milli <= 0 {
        return Err(String::from("scaleMilli must be positive"));
    }
    Ok(scale_milli as f64 / 1000.0)
}

fn output_fmt_from_i64(code: i64) -> Result<OutputFormat, String> {
    let c = u32::try_from(code).map_err(|_| format!("invalid format code: {code}"))?;
    OutputFormat::from_code(c).map_err(|e| e.message().to_string())
}

// ---- Envelope C-ABI for Native `LayerOffscreen` ----

/// # Safety
/// Non-null string pointers must be valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_canvas_hex(
    width: i64,
    height: i64,
    scale_milli: i64,
    fmt_code: i64,
    ops_hex: *const c_char,
    slots_csv: *const c_char,
) -> *const c_char {
    wrap_envelope(|| {
        let w = i64_to_u32(width)?;
        let h = i64_to_u32(height)?;
        let scale = scale_from_milli(scale_milli)?;
        let fmt = output_fmt_from_i64(fmt_code)?;
        let ops_str = unsafe { read_c_str(ops_hex) }.ok_or("invalid ops_hex pointer")?;
        let slots_str = unsafe { read_c_str(slots_csv) }.unwrap_or("");
        let ops = decode_hex(ops_str).map_err(|e| e.message().to_string())?;
        let slots = parse_slots_csv(slots_str).map_err(|e| e.message().to_string())?;
        let img =
            render_canvas_ops_rgba(w, h, scale, &ops, &slots).map_err(|e| e.message().to_string())?;
        let out = format_rgba_output(&img, fmt).map_err(|e| e.message().to_string())?;
        Ok(format_ok_envelope(img.width(), img.height(), &out))
    })
}

/// # Safety
/// Non-null string pointers must be valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_svg_hex(
    width: i64,
    height: i64,
    scale_milli: i64,
    fmt_code: i64,
    svg: *const c_char,
    fonts_csv: *const c_char,
) -> *const c_char {
    wrap_envelope(|| {
        let w = i64_to_u32(width)?;
        let h = i64_to_u32(height)?;
        let scale = scale_from_milli(scale_milli)?;
        let fmt = output_fmt_from_i64(fmt_code)?;
        let svg_str = unsafe { read_c_str(svg) }.ok_or("invalid svg pointer")?;
        let fonts_str = unsafe { read_c_str(fonts_csv) }.unwrap_or("");
        let owned_fonts = parse_fonts_hex_csv(fonts_str).map_err(|e| e.message().to_string())?;
        let font_refs: Vec<&[u8]> = owned_fonts.iter().map(Vec::as_slice).collect();
        let img = render_svg_rgba_scaled(svg_str, w, h, scale, &font_refs)
            .map_err(|e| e.message().to_string())?;
        let out = format_rgba_output(&img, fmt).map_err(|e| e.message().to_string())?;
        Ok(format_ok_envelope(img.width(), img.height(), &out))
    })
}

/// # Safety
/// Non-null `input_hex` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_decode_image_hex(
    input_hex: *const c_char,
) -> *const c_char {
    wrap_envelope(|| {
        let hex = unsafe { read_c_str(input_hex) }.ok_or("invalid input_hex pointer")?;
        let bytes = decode_hex(hex).map_err(|e| e.message().to_string())?;
        let img = codec::decode(&bytes).map_err(|e| e.message().to_string())?;
        Ok(format_ok_envelope(img.width(), img.height(), img.pixels()))
    })
}

/// # Safety
/// Non-null `input_hex` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_encode_image_hex(
    width: i64,
    height: i64,
    src_fmt: i64,
    dst_fmt: i64,
    input_hex: *const c_char,
) -> *const c_char {
    wrap_envelope(|| {
        let w = i64_to_u32(width)?;
        let h = i64_to_u32(height)?;
        let sf = output_fmt_from_i64(src_fmt)?;
        let df = output_fmt_from_i64(dst_fmt)?;
        let hex = unsafe { read_c_str(input_hex) }.ok_or("invalid input_hex pointer")?;
        let bytes = decode_hex(hex).map_err(|e| e.message().to_string())?;
        let rgba = match sf {
            OutputFormat::Rgba8 => {
                RgbaImage::new(w, h, bytes).map_err(|e| e.message().to_string())?
            }
            OutputFormat::Png => codec::decode(&bytes).map_err(|e| e.message().to_string())?,
        };
        let out = match df {
            OutputFormat::Rgba8 => rgba.pixels().to_vec(),
            OutputFormat::Png => {
                codec::encode(&rgba, ImageFormatKind::Png).map_err(|e| e.message().to_string())?
            }
        };
        Ok(format_ok_envelope(rgba.width(), rgba.height(), &out))
    })
}

/// # Safety
/// Non-null `input_hex` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_resize_image_hex(
    src_w: i64,
    src_h: i64,
    dst_w: i64,
    dst_h: i64,
    fmt_code: i64,
    input_hex: *const c_char,
) -> *const c_char {
    wrap_envelope(|| {
        let sw = i64_to_u32(src_w)?;
        let sh = i64_to_u32(src_h)?;
        let dw = i64_to_u32(dst_w)?;
        let dh = i64_to_u32(dst_h)?;
        let fmt = output_fmt_from_i64(fmt_code)?;
        let hex = unsafe { read_c_str(input_hex) }.ok_or("invalid input_hex pointer")?;
        let bytes = decode_hex(hex).map_err(|e| e.message().to_string())?;
        let src = match fmt {
            OutputFormat::Rgba8 => {
                RgbaImage::new(sw, sh, bytes).map_err(|e| e.message().to_string())?
            }
            OutputFormat::Png => codec::decode(&bytes).map_err(|e| e.message().to_string())?,
        };
        let resized = codec::resize_rgba(&src, dw, dh).map_err(|e| e.message().to_string())?;
        let out = format_rgba_output(&resized, fmt).map_err(|e| e.message().to_string())?;
        Ok(format_ok_envelope(resized.width(), resized.height(), &out))
    })
}

// ---- Stateless Binary / File C-ABI for `std/ui_media` ----

/// # Safety
/// `out` and `len` must be writable and disjoint; `svg` must be valid NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_svg_png_bin(
    svg: *const c_char,
    width: i64,
    height: i64,
    out: *mut *const u8,
    len: *mut usize,
) -> i32 {
    clear_bin(out, len);
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<Vec<u8>> {
        let s = unsafe { read_c_str(svg)? };
        let w = u32::try_from(width).ok()?;
        let h = u32::try_from(height).ok()?;
        tky_offscreen_core::svg::render_svg_png(s, w, h, &[]).ok()
    }));
    match res {
        Ok(Some(png)) => store_bin(png, out, len),
        _ => -1,
    }
}

/// # Safety
/// `svg` must be valid NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_svg_checksum(
    svg: *const c_char,
    width: i64,
    height: i64,
) -> i64 {
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<i64> {
        let s = unsafe { read_c_str(svg)? };
        let w = u32::try_from(width).ok()?;
        let h = u32::try_from(height).ok()?;
        let img = render_svg_rgba_scaled(s, w, h, 1.0, &[]).ok()?;
        Some(fnv1a_checksum_63(img.pixels()))
    }));
    res.ok().flatten().unwrap_or(ERR_INVALID)
}

/// # Safety
/// `rgba_slab` must point to a valid 64-byte aligned IBSL v1 slab if non-null;
/// `out` and `len` must be writable and disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_encode_rgba_slab_png_bin(
    width: i64,
    height: i64,
    rgba_slab: *const TkyUiSlabHeader,
    out: *mut *const u8,
    len: *mut usize,
) -> i32 {
    clear_bin(out, len);
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<Vec<u8>> {
        let img = slab_to_rgba(width, height, rgba_slab)?;
        codec::encode_png(img.width(), img.height(), img.pixels()).ok()
    }));
    match res {
        Ok(Some(png)) => store_bin(png, out, len),
        _ => -1,
    }
}

/// Resize an IBSL v1 `i64` slab of packed `0xRRGGBBAA` pixels into a stateless
/// straight RGBA8888 output buffer (`dst_w * dst_h * 4` bytes).
///
/// # Safety
/// `rgba_slab` must point to a valid 64-byte aligned IBSL v1 slab if non-null;
/// `out` and `len` must be writable and disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_icon_resize_rgba_bin(
    src_w: i64,
    src_h: i64,
    rgba_slab: *const TkyUiSlabHeader,
    dst_w: i64,
    dst_h: i64,
    out: *mut *const u8,
    len: *mut usize,
) -> i32 {
    clear_bin(out, len);
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<Vec<u8>> {
        let dw = u32::try_from(dst_w).ok()?;
        let dh = u32::try_from(dst_h).ok()?;
        let src = slab_to_rgba(src_w, src_h, rgba_slab)?;
        let resized = codec::resize_rgba(&src, dw, dh).ok()?;
        Some(resized.into_parts().2)
    }));
    match res {
        Ok(Some(rgba)) => store_bin(rgba, out, len),
        _ => -1,
    }
}

/// Encode straight RGBA8888 bytes to PNG and atomically write to `dst_path`.
/// Returns output PNG byte length or `-1` on error.
///
/// # Safety
/// `rgba_ptr` must be valid for `rgba_len` bytes when `rgba_len > 0`; `dst_path`
/// must be valid NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_write_rgba_png(
    width: i64,
    height: i64,
    rgba_ptr: *const u8,
    rgba_len: usize,
    dst_path: *const c_char,
) -> i64 {
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<i64> {
        let w = u32::try_from(width).ok()?;
        let h = u32::try_from(height).ok()?;
        let bytes = unsafe { read_slice(rgba_ptr, rgba_len)? };
        let dst = unsafe { read_c_str(dst_path)? };
        if dst.is_empty() {
            return None;
        }
        let png = codec::encode_png(w, h, bytes).ok()?;
        write_atomic(Path::new(dst), &png)?;
        i64::try_from(png.len()).ok()
    }));
    res.ok().flatten().unwrap_or(ERR_INVALID)
}

/// Decode `src_path` by file signature, resize to `dst_w x dst_h` via
/// premultiplied-alpha Lanczos3 resampling, and write atomically to `dst_path`.
/// Returns output PNG byte length or `-1` on error.
///
/// # Safety
/// `src_path` and `dst_path` must be valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_icon_resize_png(
    src_path: *const c_char,
    dst_w: i64,
    dst_h: i64,
    dst_path: *const c_char,
) -> i64 {
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<i64> {
        let dw = u32::try_from(dst_w).ok()?;
        let dh = u32::try_from(dst_h).ok()?;
        let src = unsafe { read_c_str(src_path)? };
        let dst = unsafe { read_c_str(dst_path)? };
        if src.is_empty() || dst.is_empty() {
            return None;
        }
        let input_bytes = fs::read(Path::new(src)).ok()?;
        let png = codec::resize_icon_png(&input_bytes, dw, dh).ok()?;
        write_atomic(Path::new(dst), &png)?;
        i64::try_from(png.len()).ok()
    }));
    res.ok().flatten().unwrap_or(ERR_INVALID)
}

// ---- Direct Binary C-ABI for Swift / macOS `TkyAppKitHost.swift` ----

/// Render SVG into straight RGBA8888 bytes stored in a thread-local buffer.
/// Copy before the next `*_bin` / `*_rgba_buf` call on the same thread.
///
/// # Safety
/// Input pointers must be readable for their lengths; output pointers must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_svg_rgba_buf(
    svg_ptr: *const u8,
    svg_len: usize,
    width: u32,
    height: u32,
    scale: f64,
    fonts_pack_ptr: *const u8,
    fonts_pack_len: usize,
    out_rgba: *mut *const u8,
    out_len: *mut usize,
    out_px_w: *mut u32,
    out_px_h: *mut u32,
) -> i32 {
    clear_rgba_out(out_rgba, out_len, out_px_w, out_px_h);
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<RgbaImage> {
        let svg_bytes = unsafe { read_slice(svg_ptr, svg_len)? };
        let svg_str = core::str::from_utf8(svg_bytes).ok()?;
        let fonts_bytes = unsafe { read_slice(fonts_pack_ptr, fonts_pack_len)? };
        let fonts = unpack_fonts_table(fonts_bytes).ok()?;
        render_svg_rgba_scaled(svg_str, width, height, scale, &fonts).ok()
    }));
    match res {
        Ok(Some(img)) => {
            let (pw, ph, pixels) = img.into_parts();
            if !out_px_w.is_null() {
                unsafe { out_px_w.write(pw) };
            }
            if !out_px_h.is_null() {
                unsafe { out_px_h.write(ph) };
            }
            store_bin(pixels, out_rgba, out_len)
        }
        _ => -1,
    }
}

/// Render `TCNV v1` `CanvasOp` bytes into straight RGBA8888 bytes stored in a
/// thread-local buffer. Copy before the next `*_bin` / `*_rgba_buf` call on the same thread.
///
/// # Safety
/// Input pointers must be readable for their lengths; output pointers must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ui_offscreen_render_canvas_rgba_buf(
    width: u32,
    height: u32,
    scale: f64,
    ops_ptr: *const u8,
    ops_len: usize,
    slots_ptr: *const f64,
    slots_len: usize,
    out_rgba: *mut *const u8,
    out_len: *mut usize,
    out_px_w: *mut u32,
    out_px_h: *mut u32,
) -> i32 {
    clear_rgba_out(out_rgba, out_len, out_px_w, out_px_h);
    let res = catch_unwind(AssertUnwindSafe(|| -> Option<RgbaImage> {
        let ops = unsafe { read_slice(ops_ptr, ops_len)? };
        let slots = unsafe { read_f64_slice(slots_ptr, slots_len)? };
        render_canvas_ops_rgba(width, height, scale, ops, slots).ok()
    }));
    match res {
        Ok(Some(img)) => {
            let (pw, ph, pixels) = img.into_parts();
            if !out_px_w.is_null() {
                unsafe { out_px_w.write(pw) };
            }
            if !out_px_h.is_null() {
                unsafe { out_px_h.write(ph) };
            }
            store_bin(pixels, out_rgba, out_len)
        }
        _ => -1,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::alloc::{alloc_zeroed, dealloc, Layout};

    struct TestSlab {
        ptr: *mut u8,
        layout: Layout,
    }

    impl TestSlab {
        fn new_i64(values: &[i64]) -> Self {
            Self::with_header(IBSL_MAGIC, IBSL_VERSION, IBSL_ELEM_SIZE_I64, values)
        }

        fn new_custom(magic: [u8; 4], version: u32, elem_size: u64, values: &[i64]) -> Self {
            Self::with_header(magic, version, elem_size, values)
        }

        fn with_header(magic: [u8; 4], version: u32, elem_size: u64, values: &[i64]) -> Self {
            let header_size = core::mem::size_of::<TkyUiSlabHeader>();
            let payload_size = core::mem::size_of_val(values);
            let total_size = header_size + payload_size;
            let align = core::mem::align_of::<TkyUiSlabHeader>();
            let Ok(layout) = Layout::from_size_align(total_size, align) else {
                panic!("invalid test slab layout");
            };
            let ptr = unsafe { alloc_zeroed(layout) };
            if ptr.is_null() {
                panic!("test slab allocation failed");
            }
            let header = TkyUiSlabHeader {
                hdr: TkyUiObjHeader {
                    rc: 1,
                    kind: 7,
                    tag: 0,
                    drop_fn: core::ptr::null(),
                },
                magic,
                version,
                len: values.len() as u64,
                elem_size,
                pad: [0u8; 16],
            };
            unsafe {
                core::ptr::write(ptr as *mut TkyUiSlabHeader, header);
                if !values.is_empty() {
                    let dst = ptr.add(header_size) as *mut i64;
                    core::ptr::copy_nonoverlapping(values.as_ptr(), dst, values.len());
                }
            }
            Self { ptr, layout }
        }

        fn as_ptr(&self) -> *const TkyUiSlabHeader {
            self.ptr as *const TkyUiSlabHeader
        }
    }

    impl Drop for TestSlab {
        fn drop(&mut self) {
            unsafe {
                dealloc(self.ptr, self.layout);
            }
        }
    }

    #[test]
    fn slab_reader_rejects_null_and_invalid_headers() {
        let valid = TestSlab::new_i64(&[10, 20, 30]);
        let bad_magic = TestSlab::new_custom(*b"XXXX", 1, 8, &[1]);
        let bad_version = TestSlab::new_custom(*b"IBSL", 2, 8, &[1]);
        let bad_elem_size = TestSlab::new_custom(*b"IBSL", 1, 4, &[1]);
        let empty = TestSlab::new_i64(&[]);

        unsafe {
            assert!(read_i64_slab(core::ptr::null()).is_none());
            assert_eq!(read_i64_slab(valid.as_ptr()), Some(&[10, 20, 30][..]));
            assert_eq!(read_i64_slab(empty.as_ptr()), Some(&[][..]));
            assert!(read_i64_slab(bad_magic.as_ptr()).is_none());
            assert!(read_i64_slab(bad_version.as_ptr()).is_none());
            assert!(read_i64_slab(bad_elem_size.as_ptr()).is_none());
            assert!(read_i64_slab(empty.ptr.add(1).cast()).is_none());
            (*empty.ptr.cast::<TkyUiSlabHeader>()).len = isize::MAX as u64 / 8 + 1;
            assert!(read_i64_slab(empty.as_ptr()).is_none());
        }
    }

    #[test]
    fn stateless_envelope_and_binary_wrappers_roundtrip() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="6"><rect x="0" y="0" width="8" height="6" fill="rgb(16,185,129)"/></svg>"#;
        let c_svg = CString::new(svg).expect("cstring");
        let empty = CString::new("").expect("cstring");

        let svg_env = unsafe {
            CStr::from_ptr(tky_ui_offscreen_render_svg_hex(
                8,
                6,
                1000,
                1,
                c_svg.as_ptr(),
                empty.as_ptr(),
            ))
            .to_str()
            .expect("utf8")
            .to_string()
        };
        assert!(svg_env.starts_with("OK:8:6:89504e47"), "got {svg_env}");

        let sum1 = unsafe { tky_ui_offscreen_render_svg_checksum(c_svg.as_ptr(), 8, 6) };
        let sum2 = unsafe { tky_ui_offscreen_render_svg_checksum(c_svg.as_ptr(), 8, 6) };
        assert!(sum1 >= 0 && sum1 == sum2);

        let mut ops = b"TCNV\x01\x00\x00\x00\x02\x00\x00\x00".to_vec();
        ops.push(0x09);
        ops.push(0x00);
        ops.extend_from_slice(&[255, 0, 0, 255]);
        ops.push(0x1C);
        for v in [0.0f64, 0.0, 4.0, 4.0] {
            ops.push(0x00);
            ops.extend_from_slice(&v.to_le_bytes());
        }
        let ops_hex = CString::new(tky_offscreen_core::envelope::encode_hex(&ops)).expect("hex");
        let canvas_env = unsafe {
            CStr::from_ptr(tky_ui_offscreen_render_canvas_hex(
                8,
                6,
                1000,
                0,
                ops_hex.as_ptr(),
                empty.as_ptr(),
            ))
            .to_str()
            .expect("utf8")
            .to_string()
        };
        assert!(canvas_env.starts_with("OK:8:6:ff0000ff"), "got {canvas_env}");

        let mut ptr = core::ptr::null();
        let mut len = 0usize;
        let mut pw = 0u32;
        let mut ph = 0u32;
        let rc = unsafe {
            tky_ui_offscreen_render_svg_rgba_buf(
                svg.as_ptr(),
                svg.len(),
                8,
                6,
                2.0,
                core::ptr::null(),
                0,
                &mut ptr,
                &mut len,
                &mut pw,
                &mut ph,
            )
        };
        assert_eq!(rc, 0);
        assert_eq!((pw, ph, len), (16, 12, 16 * 12 * 4));
    }

    #[test]
    fn icon_resize_rgba_bin_and_atomic_png_write() {
        let packed = vec![0xFFFF_FFFFi64; 16 * 16];
        let slab = TestSlab::new_i64(&packed);
        let mut ptr = core::ptr::null();
        let mut len = 0usize;
        let rc = unsafe {
            tky_ui_icon_resize_rgba_bin(16, 16, slab.as_ptr(), 8, 8, &mut ptr, &mut len)
        };
        assert_eq!(rc, 0);
        assert_eq!(len, 8 * 8 * 4);
        let rgba = unsafe { core::slice::from_raw_parts(ptr, len) }.to_vec();

        let src_path = std::env::temp_dir().join(format!("tky_off_src_{}.png", std::process::id()));
        let dst_path = std::env::temp_dir().join(format!("tky_off_dst_{}.png", std::process::id()));
        let c_src = CString::new(src_path.to_string_lossy().into_owned()).expect("c_src");
        let c_dst = CString::new(dst_path.to_string_lossy().into_owned()).expect("c_dst");

        let written = unsafe {
            tky_ui_offscreen_write_rgba_png(8, 8, rgba.as_ptr(), rgba.len(), c_dst.as_ptr())
        };
        assert!(written > 33);
        let written2 = unsafe {
            tky_ui_offscreen_write_rgba_png(8, 8, rgba.as_ptr(), rgba.len(), c_src.as_ptr())
        };
        assert!(written2 > 33);
        let resized_len = unsafe { tky_ui_icon_resize_png(c_src.as_ptr(), 4, 4, c_dst.as_ptr()) };
        assert!(resized_len > 33);
        let _ = fs::remove_file(&src_path);
        let _ = fs::remove_file(&dst_path);
    }

    #[test]
    fn reject_null_and_invalid_inputs_without_panicking() {
        let mut ptr = core::ptr::null();
        let mut len = 0usize;
        unsafe {
            assert_eq!(
                tky_ui_offscreen_render_svg_png_bin(core::ptr::null(), 8, 8, &mut ptr, &mut len),
                -1
            );
            assert!(ptr.is_null() && len == 0);
            assert_eq!(
                tky_ui_offscreen_render_svg_checksum(core::ptr::null(), 8, 8),
                ERR_INVALID
            );
            assert_eq!(
                tky_ui_icon_resize_png(core::ptr::null(), 8, 8, core::ptr::null()),
                ERR_INVALID
            );
            assert_eq!(
                tky_ui_offscreen_write_rgba_png(
                    8,
                    8,
                    core::ptr::null(),
                    0,
                    core::ptr::null()
                ),
                ERR_INVALID
            );
            let err_ptr = tky_ui_offscreen_render_canvas_hex(
                0,
                8,
                1000,
                0,
                c"".as_ptr(),
                c"".as_ptr(),
            );
            let err_s = CStr::from_ptr(err_ptr).to_str().expect("utf8");
            assert!(err_s.starts_with("ERR:"), "got {err_s}");
        }
    }

    #[test]
    fn canvas_rgba_buf_rejects_misaligned_and_oversized_slices() {
        let mut out_rgba = core::ptr::null();
        let mut out_len = 0usize;
        let mut out_pw = 0u32;
        let mut out_ph = 0u32;

        let ops = b"TCNV\x01\x00\x00\x00\x00\x00\x00\x00";
        let aligned_backing = [0.0f64; 2];
        let misaligned_ptr = unsafe { aligned_backing.as_ptr().cast::<u8>().add(1) }.cast::<f64>();
        let oversized_slots_len = (isize::MAX as usize) / core::mem::size_of::<f64>() + 1;

        unsafe {
            assert!(read_slice(ops.as_ptr(), (isize::MAX as usize) + 1).is_none());
            assert!(read_f64_slice(core::ptr::null(), 0).is_some());
            assert!(read_f64_slice(core::ptr::null(), 1).is_none());
            assert!(read_f64_slice(misaligned_ptr, 1).is_none());
            assert!(read_f64_slice(aligned_backing.as_ptr(), oversized_slots_len).is_none());

            assert_eq!(
                tky_ui_offscreen_render_canvas_rgba_buf(
                    4,
                    4,
                    1.0,
                    ops.as_ptr(),
                    ops.len(),
                    misaligned_ptr,
                    1,
                    &mut out_rgba,
                    &mut out_len,
                    &mut out_pw,
                    &mut out_ph,
                ),
                -1
            );
            assert!(out_rgba.is_null() && out_len == 0 && out_pw == 0 && out_ph == 0);

            assert_eq!(
                tky_ui_offscreen_render_canvas_rgba_buf(
                    4,
                    4,
                    1.0,
                    ops.as_ptr(),
                    ops.len(),
                    aligned_backing.as_ptr(),
                    oversized_slots_len,
                    &mut out_rgba,
                    &mut out_len,
                    &mut out_pw,
                    &mut out_ph,
                ),
                -1
            );
            assert!(out_rgba.is_null() && out_len == 0 && out_pw == 0 && out_ph == 0);
        }
    }

    #[test]
    fn write_atomic_retries_on_existing_temp_file_and_randomizes_suffix() {
        let dir = std::env::temp_dir().join(format!(
            "tky-ui-offscreen-atomic-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        let target = dir.join("out.png");
        let collide = dir.join(".out.png.collide");
        fs::write(&collide, b"occupied").expect("seed collision");

        let p1 = temp_sibling_path(&target);
        let p2 = temp_sibling_path(&target);
        assert_ne!(p1, p2);

        let mut attempt = 0usize;
        let ok = write_atomic_with_candidate(&target, b"payload", |t| {
            attempt += 1;
            if attempt == 1 {
                collide.clone()
            } else {
                temp_sibling_path(t)
            }
        });
        assert!(ok.is_some());
        assert_eq!(attempt, 2);
        assert_eq!(fs::read(&target).expect("read"), b"payload");
        assert_eq!(fs::read(&collide).expect("read collide"), b"occupied");
        let _ = fs::remove_dir_all(&dir);
    }
}
