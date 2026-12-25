//! Thin zero-import `wasm32-unknown-unknown` linear-memory C-ABI wrapper over
//! `tky-offscreen-core` implementing `canvas-wire-spec.md` Section 9.
//!
//! Exports the 8 required symbols (`memory`, `alloc`, `dealloc`, `render_canvas_ops`,
//! `render_svg`, `decode_image`, `encode_image`, `resize_image`) plus thin
//! `tky_offscreen_*` forwarding aliases. Zero duplicated drawing/codec logic.

use std::alloc::{Layout, alloc as rust_alloc, dealloc as rust_dealloc};

use tky_offscreen_core::{
    ErrorKind, ImageFormatKind, OffscreenError, OutputFormat, RgbaImage, canvas, codec,
    envelope::unpack_fonts_table, format_rgba_output, svg,
};

const STATUS_OK: u32 = 0;
const STATUS_INVALID_INPUT: u32 = 1;
const STATUS_INVALID_WIRE: u32 = 2;
const STATUS_UNSUPPORTED_FORMAT: u32 = 4;
const STATUS_INTERNAL_ERROR: u32 = 5;
const ALIGN: usize = 8;

fn status_for_error(err: &OffscreenError) -> u32 {
    match err.kind() {
        ErrorKind::InvalidDimensions
        | ErrorKind::PixelBudgetExceeded
        | ErrorKind::InvalidBufferLength
        | ErrorKind::SvgParseFailed => STATUS_INVALID_INPUT,
        ErrorKind::InvalidWire => STATUS_INVALID_WIRE,
        ErrorKind::UnsupportedFormat => STATUS_UNSUPPORTED_FORMAT,
        ErrorKind::DecodeFailed
        | ErrorKind::EncodeFailed
        | ErrorKind::ResizeFailed
        | ErrorKind::RenderFailed => STATUS_INTERNAL_ERROR,
    }
}

fn alloc_bytes(len: usize) -> *mut u8 {
    if len == 0 {
        return core::ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(len, ALIGN) else {
        return core::ptr::null_mut();
    };
    unsafe { rust_alloc(layout) }
}

unsafe fn dealloc_bytes(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    if let Ok(layout) = Layout::from_size_align(len, ALIGN) {
        unsafe { rust_dealloc(ptr, layout) };
    }
}

fn into_owned_raw(mut data: Vec<u8>) -> (u32, u32) {
    if data.is_empty() {
        return (0, 0);
    }
    let len = data.len();
    let ptr = alloc_bytes(len);
    if ptr.is_null() {
        return (0, 0);
    }
    unsafe { core::ptr::copy_nonoverlapping(data.as_ptr(), ptr, len) };
    data.clear();
    (ptr as usize as u32, len as u32)
}

unsafe fn write_hdr(out_hdr_ptr: u32, status: u32, out_ptr: u32, out_len: u32, w: u32, h: u32) {
    if out_hdr_ptr == 0 {
        return;
    }
    let dst = out_hdr_ptr as usize as *mut u32;
    unsafe {
        dst.add(0).write_unaligned(status.to_le());
        dst.add(1).write_unaligned(out_ptr.to_le());
        dst.add(2).write_unaligned(out_len.to_le());
        dst.add(3).write_unaligned(w.to_le());
        dst.add(4).write_unaligned(h.to_le());
    }
}

unsafe fn write_result(out_hdr_ptr: u32, res: Result<(u32, u32, Vec<u8>), OffscreenError>) {
    match res {
        Ok((w, h, bytes)) => {
            let (p, n) = into_owned_raw(bytes);
            unsafe { write_hdr(out_hdr_ptr, STATUS_OK, p, n, w, h) };
        }
        Err(err) => {
            let st = status_for_error(&err);
            let (p, n) = into_owned_raw(err.message().as_bytes().to_vec());
            unsafe { write_hdr(out_hdr_ptr, st, p, n, 0, 0) };
        }
    }
}

unsafe fn read_bytes<'a>(ptr: u32, len: u32) -> Result<&'a [u8], OffscreenError> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr == 0 {
        return Err(OffscreenError::new(
            ErrorKind::InvalidBufferLength,
            "null input pointer with non-zero length",
        ));
    }
    Ok(unsafe { core::slice::from_raw_parts(ptr as usize as *const u8, len as usize) })
}

fn read_slots(slots_ptr: u32, slots_count: u32) -> Result<Vec<f64>, OffscreenError> {
    if slots_count == 0 {
        return Ok(Vec::new());
    }
    let byte_len = (slots_count as usize)
        .checked_mul(8)
        .ok_or_else(|| OffscreenError::new(ErrorKind::InvalidBufferLength, "slots length overflow"))?;
    let bytes = unsafe { read_bytes(slots_ptr, u32::try_from(byte_len).map_err(|_| OffscreenError::new(ErrorKind::InvalidBufferLength, "slots length overflow"))?)? };
    let mut out = Vec::with_capacity(slots_count as usize);
    for chunk in bytes.chunks_exact(8) {
        let arr: [u8; 8] = chunk
            .try_into()
            .map_err(|_| OffscreenError::new(ErrorKind::InvalidWire, "invalid slot chunk"))?;
        let v = f64::from_le_bytes(arr);
        out.push(if v.is_finite() { v } else { 0.0 });
    }
    Ok(out)
}

#[unsafe(no_mangle)]
pub extern "C" fn alloc(len: u32) -> u32 {
    alloc_bytes(len as usize) as usize as u32
}

/// # Safety
/// `ptr` and `len` must match an active allocation returned by [`alloc`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dealloc(ptr: u32, len: u32) {
    unsafe { dealloc_bytes(ptr as usize as *mut u8, len as usize) };
}

/// # Safety
/// Input ranges must be valid in linear memory; `out_hdr_ptr` must be writable for 20 bytes.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn render_canvas_ops(
    width: u32,
    height: u32,
    scale: f64,
    ops_ptr: u32,
    ops_len: u32,
    slots_ptr: u32,
    slots_count: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    let res = (|| -> Result<(u32, u32, Vec<u8>), OffscreenError> {
        let fmt = OutputFormat::from_code(format_code)?;
        let ops = unsafe { read_bytes(ops_ptr, ops_len)? };
        let slots = read_slots(slots_ptr, slots_count)?;
        let img = canvas::render_canvas_ops_rgba(width, height, scale, ops, &slots)?;
        let out = format_rgba_output(&img, fmt)?;
        Ok((img.width(), img.height(), out))
    })();
    unsafe { write_result(out_hdr_ptr, res) };
}

/// # Safety
/// Input ranges must be valid in linear memory; `out_hdr_ptr` must be writable for 20 bytes.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn render_svg(
    svg_ptr: u32,
    svg_len: u32,
    width: u32,
    height: u32,
    scale: f64,
    fonts_ptr: u32,
    fonts_len: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    let res = (|| -> Result<(u32, u32, Vec<u8>), OffscreenError> {
        let fmt = OutputFormat::from_code(format_code)?;
        let svg_bytes = unsafe { read_bytes(svg_ptr, svg_len)? };
        let svg_str = core::str::from_utf8(svg_bytes)
            .map_err(|_| OffscreenError::new(ErrorKind::SvgParseFailed, "SVG must be valid UTF-8"))?;
        let fonts_bytes = unsafe { read_bytes(fonts_ptr, fonts_len)? };
        let fonts = unpack_fonts_table(fonts_bytes)?;
        let img = svg::render_svg_rgba_scaled(svg_str, width, height, scale, &fonts)?;
        let out = format_rgba_output(&img, fmt)?;
        Ok((img.width(), img.height(), out))
    })();
    unsafe { write_result(out_hdr_ptr, res) };
}

/// # Safety
/// Input range must be valid in linear memory; `out_hdr_ptr` must be writable for 20 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn decode_image(in_ptr: u32, in_len: u32, out_hdr_ptr: u32) {
    let res = (|| -> Result<(u32, u32, Vec<u8>), OffscreenError> {
        let input = unsafe { read_bytes(in_ptr, in_len)? };
        let img = codec::decode(input)?;
        let (w, h, pixels) = img.into_parts();
        Ok((w, h, pixels))
    })();
    unsafe { write_result(out_hdr_ptr, res) };
}

/// # Safety
/// Input range must be valid in linear memory; `out_hdr_ptr` must be writable for 20 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn encode_image(
    in_ptr: u32,
    in_len: u32,
    width: u32,
    height: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    let res = (|| -> Result<(u32, u32, Vec<u8>), OffscreenError> {
        let fmt = OutputFormat::from_code(format_code)?;
        let input = unsafe { read_bytes(in_ptr, in_len)? };
        let expected_rgba = (width as usize)
            .saturating_mul(height as usize)
            .saturating_mul(4);
        let img = if input.starts_with(b"\x89PNG\r\n\x1a\n") && input.len() != expected_rgba {
            codec::decode(input)?
        } else {
            RgbaImage::new(width, height, input.to_vec())?
        };
        let (out_w, out_h) = (img.width(), img.height());
        let out = match fmt {
            OutputFormat::Rgba8 => img.into_parts().2,
            OutputFormat::Png => codec::encode(&img, ImageFormatKind::Png)?,
        };
        Ok((out_w, out_h, out))
    })();
    unsafe { write_result(out_hdr_ptr, res) };
}

/// # Safety
/// Input range must be valid in linear memory; `out_hdr_ptr` must be writable for 20 bytes.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn resize_image(
    in_ptr: u32,
    in_len: u32,
    src_width: u32,
    src_height: u32,
    dst_width: u32,
    dst_height: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    let res = (|| -> Result<(u32, u32, Vec<u8>), OffscreenError> {
        let fmt = OutputFormat::from_code(format_code)?;
        let input = unsafe { read_bytes(in_ptr, in_len)? };
        let src = if input.starts_with(b"\x89PNG\r\n\x1a\n") {
            codec::decode(input)?
        } else {
            RgbaImage::new(src_width, src_height, input.to_vec())?
        };
        let resized = codec::resize_rgba(&src, dst_width, dst_height)?;
        let out = format_rgba_output(&resized, fmt)?;
        Ok((resized.width(), resized.height(), out))
    })();
    unsafe { write_result(out_hdr_ptr, res) };
}

// Thin `tky_offscreen_*` alias exports matching the task specification.
#[unsafe(no_mangle)]
pub extern "C" fn tky_offscreen_alloc(len: u32) -> u32 {
    alloc(len)
}

/// # Safety
/// Same safety contract as [`dealloc`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_offscreen_dealloc(ptr: u32, len: u32) {
    unsafe { dealloc(ptr, len) };
}

/// # Safety
/// Same safety contract as [`render_canvas_ops`].
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tky_offscreen_render_canvas_ops(
    width: u32,
    height: u32,
    scale: f64,
    ops_ptr: u32,
    ops_len: u32,
    slots_ptr: u32,
    slots_count: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    unsafe {
        render_canvas_ops(
            width,
            height,
            scale,
            ops_ptr,
            ops_len,
            slots_ptr,
            slots_count,
            format_code,
            out_hdr_ptr,
        );
    }
}

/// # Safety
/// Same safety contract as [`render_svg`].
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tky_offscreen_render_svg(
    svg_ptr: u32,
    svg_len: u32,
    width: u32,
    height: u32,
    scale: f64,
    fonts_ptr: u32,
    fonts_len: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    unsafe {
        render_svg(
            svg_ptr,
            svg_len,
            width,
            height,
            scale,
            fonts_ptr,
            fonts_len,
            format_code,
            out_hdr_ptr,
        );
    }
}

/// # Safety
/// Same safety contract as [`decode_image`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_offscreen_decode_image(in_ptr: u32, in_len: u32, out_hdr_ptr: u32) {
    unsafe { decode_image(in_ptr, in_len, out_hdr_ptr) };
}

/// # Safety
/// Same safety contract as [`encode_image`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_offscreen_encode_image(
    in_ptr: u32,
    in_len: u32,
    width: u32,
    height: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    unsafe { encode_image(in_ptr, in_len, width, height, format_code, out_hdr_ptr) };
}

/// # Safety
/// Same safety contract as [`resize_image`].
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tky_offscreen_resize_image(
    in_ptr: u32,
    in_len: u32,
    src_width: u32,
    src_height: u32,
    dst_width: u32,
    dst_height: u32,
    format_code: u32,
    out_hdr_ptr: u32,
) {
    unsafe {
        resize_image(
            in_ptr,
            in_len,
            src_width,
            src_height,
            dst_width,
            dst_height,
            format_code,
            out_hdr_ptr,
        );
    }
}
