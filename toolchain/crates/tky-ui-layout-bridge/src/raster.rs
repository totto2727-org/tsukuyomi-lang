//! Software RGBA8 rasterizer, 5x7 ASCII bitmap text renderer, and PNG export C-ABI.

use core::ffi::c_char;
use core::sync::atomic::{AtomicU64, Ordering};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::{read_c_str, read_i64_slab, HandleId, HandleTable, TkyUiSlabHeader};

const ERR_INVALID: i64 = -1;
const STATUS_OK: i64 = 0;
const MIN_DIM: i64 = 1;
const MAX_DIM: i64 = 8192;
const FNV_OFFSET_BASIS: u64 = 0xCBF2_9CE4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01B3;
static RASTER_TABLES: HandleTable<Pixmap> = HandleTable::new();
static TMP_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

use image::ImageEncoder;
use tiny_skia::{Color, ColorU8, Paint, Pixmap, Rect, Transform};
fn color(v: i64) -> Option<Color> {
    let [r, g, b, a] = u32::try_from(v).ok()?.to_be_bytes();
    Some(Color::from_rgba8(r, g, b, a))
}
fn straight(p: tiny_skia::PremultipliedColorU8) -> [u8; 4] {
    let c = p.demultiply();
    [c.red(), c.green(), c.blue(), c.alpha()]
}
pub(crate) fn encode_png(w: u32, h: u32, bytes: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    image::codecs::png::PngEncoder::new(&mut out)
        .write_image(bytes, w, h, image::ExtendedColorType::Rgba8)
        .ok()?;
    Some(out)
}
fn png(p: &Pixmap) -> Option<Vec<u8>> {
    let bytes: Vec<_> = p.pixels().iter().copied().flat_map(straight).collect();
    encode_png(p.width(), p.height(), &bytes)
}
pub(crate) fn insert_rgba_canvas(w: u32, h: u32, bytes: Vec<u8>) -> Option<i64> {
    let mut p = Pixmap::new(w, h)?;
    for (pixel, c) in p.pixels_mut().iter_mut().zip(bytes.chunks_exact(4)) {
        *pixel = ColorU8::from_rgba(c[0], c[1], c[2], c[3]).premultiply();
    }
    RASTER_TABLES.insert(p).map(HandleId::as_raw)
}
fn fill(p: &mut Pixmap, xywh: &[i64], c: Color) {
    if let Some(rect) = Rect::from_xywh(
        xywh[0] as f32,
        xywh[1] as f32,
        xywh[2] as f32,
        xywh[3] as f32,
    ) {
        let mut paint = Paint::default();
        paint.set_color(c);
        p.fill_rect(rect, &paint, Transform::identity(), None);
    }
}
fn rectangles(p: &mut Pixmap, raw: &[i64]) -> Option<()> {
    let ops = raw.chunks_exact(5);
    if !ops.remainder().is_empty() || ops.clone().any(|r| color(r[4]).is_none()) {
        return None;
    }
    for r in ops {
        fill(p, r, color(r[4])?)
    }
    Some(())
}
fn blit(p: &mut Pixmap, raw: &[i64]) -> Option<()> {
    if raw.len() != p.pixels().len() || raw.iter().any(|&v| color(v).is_none()) {
        return None;
    }
    for (pixel, &v) in p.pixels_mut().iter_mut().zip(raw) {
        *pixel = color(v)?.to_color_u8().premultiply()
    }
    Some(())
}
fn text_box(p: &mut Pixmap, b: &[i64], text: &str) -> Option<()> {
    let &[x, y, w, h, fg, bg, px, py, ..] = b else {
        return None;
    };
    if px < 0 || py < 0 {
        return None;
    }
    let ink = color(fg)?;
    fill(p, b, color(bg)?);
    let (mut dx, mut dy) = (px, py);
    for ch in text.chars() {
        if dy >= h {
            break;
        }
        if ch == '\r' {
            continue;
        }
        if ch == '\n' {
            dx = px;
            dy = dy.saturating_add(8);
            continue;
        }
        if dx >= w {
            continue;
        }
        for (row, bits) in glyph_5x7(u8::try_from(ch).unwrap_or(255))
            .into_iter()
            .enumerate()
        {
            let top = dy.saturating_add(row as i64);
            if top >= h {
                break;
            }
            for col in 0..5 {
                let left = dx.saturating_add(col);
                if left < w && bits & (16 >> col) != 0 {
                    fill(
                        p,
                        &[x.saturating_add(left), y.saturating_add(top), 1, 1],
                        ink,
                    )
                }
            }
        }
        dx = dx.saturating_add(6);
    }
    Some(())
}
fn temp_sibling_path(target: &Path) -> PathBuf {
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
    parent.join(format!(".{file_name}.tmp.{pid}.{seq}"))
}

pub(crate) fn write_atomic(target: &Path, bytes: &[u8]) -> Option<()> {
    let tmp_path = temp_sibling_path(target);
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp_path)
        .ok()?;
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

/// Fallback hollow box glyph for bytes outside printable ASCII (`0x20..=0x7E`).
const UNKNOWN_GLYPH: [u8; 7] = [
    0b11111, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11111,
];

/// Deterministic 5x7 bitmap font covering printable ASCII `0x20..=0x7E`.
const FONT_5X7: [[u8; 7]; 95] = [
    [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], // ' '
    [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04], // '!'
    [0x0A, 0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00], // '"'
    [0x0A, 0x0A, 0x1F, 0x0A, 0x1F, 0x0A, 0x0A], // '#'
    [0x04, 0x0F, 0x14, 0x0E, 0x05, 0x1E, 0x04], // '$'
    [0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03], // '%'
    [0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D], // '&'
    [0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00], // '\''
    [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02], // '('
    [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08], // ')'
    [0x00, 0x04, 0x15, 0x0E, 0x15, 0x04, 0x00], // '*'
    [0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00], // '+'
    [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08], // ','
    [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00], // '-'
    [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C], // '.'
    [0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x00], // '/'
    [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E], // '0'
    [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E], // '1'
    [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F], // '2'
    [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E], // '3'
    [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02], // '4'
    [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E], // '5'
    [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E], // '6'
    [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08], // '7'
    [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E], // '8'
    [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C], // '9'
    [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00], // ':'
    [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x04, 0x08], // ';'
    [0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02], // '<'
    [0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00], // '='
    [0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08], // '>'
    [0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04], // '?'
    [0x0E, 0x11, 0x01, 0x0D, 0x15, 0x15, 0x0E], // '@'
    [0x0E, 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11], // 'A'
    [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E], // 'B'
    [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E], // 'C'
    [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C], // 'D'
    [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F], // 'E'
    [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10], // 'F'
    [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F], // 'G'
    [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11], // 'H'
    [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E], // 'I'
    [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C], // 'J'
    [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11], // 'K'
    [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F], // 'L'
    [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11], // 'M'
    [0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11], // 'N'
    [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], // 'O'
    [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10], // 'P'
    [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D], // 'Q'
    [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11], // 'R'
    [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E], // 'S'
    [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04], // 'T'
    [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], // 'U'
    [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04], // 'V'
    [0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A], // 'W'
    [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11], // 'X'
    [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04], // 'Y'
    [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F], // 'Z'
    [0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E], // '['
    [0x00, 0x10, 0x08, 0x04, 0x02, 0x01, 0x00], // '\\'
    [0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E], // ']'
    [0x04, 0x0A, 0x11, 0x00, 0x00, 0x00, 0x00], // '^'
    [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F], // '_'
    [0x08, 0x04, 0x02, 0x00, 0x00, 0x00, 0x00], // '`'
    [0x00, 0x00, 0x0E, 0x01, 0x0F, 0x11, 0x0F], // 'a'
    [0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x1E], // 'b'
    [0x00, 0x00, 0x0E, 0x10, 0x10, 0x11, 0x0E], // 'c'
    [0x01, 0x01, 0x0D, 0x13, 0x11, 0x11, 0x0F], // 'd'
    [0x00, 0x00, 0x0E, 0x11, 0x1F, 0x10, 0x0E], // 'e'
    [0x06, 0x09, 0x08, 0x1C, 0x08, 0x08, 0x08], // 'f'
    [0x00, 0x0F, 0x11, 0x11, 0x0F, 0x01, 0x0E], // 'g'
    [0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x11], // 'h'
    [0x04, 0x00, 0x0C, 0x04, 0x04, 0x04, 0x0E], // 'i'
    [0x02, 0x00, 0x06, 0x02, 0x02, 0x12, 0x0C], // 'j'
    [0x10, 0x10, 0x12, 0x14, 0x18, 0x14, 0x12], // 'k'
    [0x0C, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E], // 'l'
    [0x00, 0x00, 0x1A, 0x15, 0x15, 0x11, 0x11], // 'm'
    [0x00, 0x00, 0x16, 0x19, 0x11, 0x11, 0x11], // 'n'
    [0x00, 0x00, 0x0E, 0x11, 0x11, 0x11, 0x0E], // 'o'
    [0x00, 0x00, 0x1E, 0x11, 0x1E, 0x10, 0x10], // 'p'
    [0x00, 0x00, 0x0D, 0x13, 0x0F, 0x01, 0x01], // 'q'
    [0x00, 0x00, 0x16, 0x19, 0x10, 0x10, 0x10], // 'r'
    [0x00, 0x00, 0x0E, 0x10, 0x0E, 0x01, 0x1E], // 's'
    [0x08, 0x08, 0x1C, 0x08, 0x08, 0x09, 0x06], // 't'
    [0x00, 0x00, 0x11, 0x11, 0x11, 0x13, 0x0D], // 'u'
    [0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04], // 'v'
    [0x00, 0x00, 0x11, 0x11, 0x15, 0x15, 0x0A], // 'w'
    [0x00, 0x00, 0x11, 0x0A, 0x04, 0x0A, 0x11], // 'x'
    [0x00, 0x00, 0x11, 0x11, 0x0F, 0x01, 0x0E], // 'y'
    [0x00, 0x00, 0x1F, 0x02, 0x04, 0x08, 0x1F], // 'z'
    [0x02, 0x04, 0x04, 0x08, 0x04, 0x04, 0x02], // '{'
    [0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04], // '|'
    [0x08, 0x04, 0x04, 0x02, 0x04, 0x04, 0x08], // '}'
    [0x00, 0x00, 0x08, 0x15, 0x02, 0x00, 0x00], // '~'
];

fn glyph_5x7(byte: u8) -> [u8; 7] {
    if (0x20..=0x7E).contains(&byte) {
        FONT_5X7[(byte - 0x20) as usize]
    } else {
        UNKNOWN_GLYPH
    }
}

/// Create a new RGBA8 canvas with dimensions in `1..=8192`, returning its handle ID or `-1`.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_create(width: i64, height: i64) -> i64 {
    if !(MIN_DIM..=MAX_DIM).contains(&width) || !(MIN_DIM..=MAX_DIM).contains(&height) {
        return ERR_INVALID;
    }
    let Some(canvas) = Pixmap::new(width as u32, height as u32) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .insert(canvas)
        .map(HandleId::as_raw)
        .unwrap_or(ERR_INVALID)
}

/// Destroy a raster canvas handle. Returns `0` on success or `-1` if missing.
///
/// # Safety
/// Safe to call with any integer handle value; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_destroy(handle: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    if RASTER_TABLES.remove(id) {
        STATUS_OK
    } else {
        ERR_INVALID
    }
}

/// Clear the entire canvas to packed RGBA `((r*256+g)*256+b)*256+a`.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_clear(handle: i64, rgba: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Some(color) = color(rgba) else {
        return ERR_INVALID;
    };
    match RASTER_TABLES.with_mut(id, |canvas| canvas.fill(color)) {
        Some(()) => STATUS_OK,
        None => ERR_INVALID,
    }
}

/// Fill batches of `[x, y, w, h, rgba, ...]` rectangles using Porter-Duff source-over blending.
///
/// # Safety
/// If `rect_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_fill_rect(
    handle: i64,
    rect_slab: *const TkyUiSlabHeader,
) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Some(raw) = read_i64_slab(rect_slab) else {
        return ERR_INVALID;
    };
    match RASTER_TABLES.with_mut(id, |canvas| rectangles(canvas, raw)) {
        Some(Some(())) => STATUS_OK,
        Some(None) | None => ERR_INVALID,
    }
}

/// Draw a clipped text box `[x, y, w, h, fg_rgba, bg_rgba, pad_x, pad_y]` with 5x7 ASCII glyphs.
///
/// # Safety
/// If `box_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements. If `text` is non-null,
/// it must point to a valid NUL-terminated C string for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_draw_text_box(
    handle: i64,
    box_slab: *const TkyUiSlabHeader,
    text: *const c_char,
) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Some(raw_box) = read_i64_slab(box_slab) else {
        return ERR_INVALID;
    };
    let Some(text) = read_c_str(text) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .with_mut(id, |p| text_box(p, raw_box, text))
        .flatten()
        .map_or(ERR_INVALID, |()| STATUS_OK)
}
/// Overwrite the entire canvas with `width * height` packed RGBA integers from `rgba_slab`.
///
/// # Safety
/// If `rgba_slab` is non-null, it must point to a valid, initialized 64-byte aligned
/// [`TkyUiSlabHeader`] followed by `len` initialized `i64` elements for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_blit_rgba_slab(
    handle: i64,
    rgba_slab: *const TkyUiSlabHeader,
) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Some(raw) = read_i64_slab(rgba_slab) else {
        return ERR_INVALID;
    };
    match RASTER_TABLES.with_mut(id, |canvas| blit(canvas, raw)) {
        Some(Some(())) => STATUS_OK,
        Some(None) | None => ERR_INVALID,
    }
}

/// Return the packed RGBA value at `(x, y)` in `0..=0xFFFFFFFF`, or `-1` if out of bounds.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_get_pixel(handle: i64, x: i64, y: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .with(id, |canvas| {
            if x >= i64::from(canvas.width()) || y >= i64::from(canvas.height()) {
                return None;
            }
            canvas
                .pixel(x.try_into().ok()?, y.try_into().ok()?)
                .map(|p| i64::from(u32::from_be_bytes(straight(p))))
        })
        .flatten()
        .unwrap_or(ERR_INVALID)
}

/// Return the positive 63-bit FNV-1a checksum of the canvas RGBA bytes, or `-1` if invalid.
///
/// # Safety
/// Safe to call with any integer handle value; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_checksum(handle: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .with(id, |p| {
            (p.data().iter().fold(FNV_OFFSET_BASIS, |hash, &b| {
                (hash ^ u64::from(b)).wrapping_mul(FNV_PRIME)
            }) & i64::MAX as u64) as i64
        })
        .unwrap_or(ERR_INVALID)
}
thread_local! {
    static LAST_PNG: std::cell::RefCell<Vec<u8>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// Encode directly into a thread-owned result, independent of the canvas lifetime.
///
/// # Safety
/// Both outputs must be writable and disjoint. Copy the bytes before the next
/// call on this thread or thread exit, as the MutableBuffer ABI does.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_png_bin(
    handle: i64,
    out: *mut *const u8,
    len: *mut usize,
) -> i32 {
    if out.is_null() || len.is_null() {
        return -1;
    }
    unsafe {
        out.write(std::ptr::null());
        len.write(0);
    }
    let png = HandleId::try_from_raw(handle).and_then(|id| RASTER_TABLES.with(id, png)?);
    let Some(bytes) = png else { return -1 };
    LAST_PNG.with_borrow_mut(|slot| {
        *slot = bytes;
        unsafe {
            out.write(slot.as_ptr());
            len.write(slot.len());
        }
    });
    0
}
/// Encode the canvas to PNG and write it atomically to `path`, returning byte length.
///
/// # Safety
/// If `path` is non-null, it must point to a valid NUL-terminated C string for the duration of
/// this call.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_write_png(handle: i64, path: *const c_char) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Some(path_str) = read_c_str(path) else {
        return ERR_INVALID;
    };
    if path_str.is_empty() {
        return ERR_INVALID;
    }
    let target = Path::new(path_str);
    RASTER_TABLES
        .with(id, |canvas| {
            let bytes = png(canvas)?;
            write_atomic(target, &bytes)?;
            i64::try_from(bytes.len()).ok()
        })
        .flatten()
        .unwrap_or(ERR_INVALID)
}

/// Return the count of currently active raster canvas handles, or `-1` on lock error.
///
/// # Safety
/// Safe to call from any thread; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_active_handles() -> i64 {
    RASTER_TABLES.active_count()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{handle_test_guard, TestSlab};
    use std::ffi::CString;

    fn pack(r: u8, g: u8, b: u8, a: u8) -> i64 {
        ((i64::from(r)) << 24) | ((i64::from(g)) << 16) | ((i64::from(b)) << 8) | i64::from(a)
    }

    #[test]
    fn bulk_png_survives_destroy_and_clears_stale_outputs() {
        let _guard = handle_test_guard();
        unsafe {
            let h = tky_ui_raster_create(1, 1);
            let mut ptr = std::ptr::null();
            let mut len = 0;
            assert_eq!(tky_ui_raster_png_bin(h, &mut ptr, &mut len), 0);
            assert_eq!(tky_ui_raster_destroy(h), STATUS_OK);
            assert!(image::load_from_memory(std::slice::from_raw_parts(ptr, len)).is_ok());
            assert_eq!(tky_ui_raster_png_bin(h, &mut ptr, &mut len), -1);
            assert!(ptr.is_null());
            assert_eq!(len, 0);
        }
    }

    #[test]
    fn alpha_blended_rects_and_clear_checksum() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_raster_active_handles() };
        let h = unsafe { tky_ui_raster_create(16, 16) };
        assert!(h >= 1);

        let bg = pack(0, 0, 255, 255);
        let red_half = pack(255, 0, 0, 128);
        let rects = TestSlab::new_i64(&[2, 2, 4, 4, red_half]);

        unsafe {
            assert_eq!(tky_ui_raster_clear(h, bg), 0);
            assert_eq!(tky_ui_raster_get_pixel(h, 0, 0), bg);
            let sum_before = tky_ui_raster_checksum(h);
            assert!(sum_before >= 0);

            assert_eq!(tky_ui_raster_fill_rect(h, rects.as_ptr()), 0);
            let blended = tky_ui_raster_get_pixel(h, 3, 3);
            assert_eq!(blended, pack(128, 0, 127, 255));
            assert_eq!(tky_ui_raster_get_pixel(h, 1, 1), bg);
            assert_ne!(tky_ui_raster_checksum(h), sum_before);

            assert_eq!(tky_ui_raster_get_pixel(h, -1, 0), -1);
            assert_eq!(tky_ui_raster_get_pixel(h, 16, 0), -1);
            assert_eq!(tky_ui_raster_destroy(h), 0);
            assert_eq!(tky_ui_raster_active_handles(), before);
        }
    }

    #[test]
    fn text_box_renders_and_clips_glyphs() {
        let _guard = handle_test_guard();
        let h = unsafe { tky_ui_raster_create(24, 16) };
        let bg = pack(10, 20, 30, 255);
        let fg = pack(255, 255, 0, 255);
        // Box width 8 clips second character 'I' after 'A' (6px advance).
        let box_slab = TestSlab::new_i64(&[2, 2, 8, 9, fg, bg, 1, 1]);
        let Ok(text) = CString::new("AI") else {
            panic!("CString failed");
        };

        unsafe {
            assert_eq!(tky_ui_raster_clear(h, pack(0, 0, 0, 255)), 0);
            assert_eq!(
                tky_ui_raster_draw_text_box(h, box_slab.as_ptr(), text.as_ptr()),
                0
            );
            // Inside box background outside glyph pixels.
            assert_eq!(tky_ui_raster_get_pixel(h, 2, 2), bg);
            // Outside box stays untouched black.
            assert_eq!(tky_ui_raster_get_pixel(h, 10, 5), pack(0, 0, 0, 255));
            // At least one pixel inside the glyph box is drawn with fg.
            let mut fg_hits = 0usize;
            for y in 3..10 {
                for x in 3..10 {
                    if tky_ui_raster_get_pixel(h, x, y) == fg {
                        fg_hits += 1;
                    }
                }
            }
            assert!(fg_hits > 0);
            assert_eq!(tky_ui_raster_destroy(h), 0);
        }
    }

    #[test]
    fn blit_rgba_slab_and_png_roundtrip() {
        let _guard = handle_test_guard();
        let h = unsafe { tky_ui_raster_create(2, 2) };
        let pixels = [
            pack(255, 0, 0, 255),
            pack(0, 255, 0, 255),
            pack(0, 0, 255, 255),
            pack(255, 255, 255, 128),
        ];
        let slab = TestSlab::new_i64(&pixels);
        let tmp_file = std::env::temp_dir().join(format!(
            "tky_ui_layout_bridge_test_{}.png",
            std::process::id()
        ));
        let Ok(c_path) = CString::new(tmp_file.to_string_lossy().into_owned()) else {
            panic!("CString path failed");
        };

        unsafe {
            assert_eq!(tky_ui_raster_blit_rgba_slab(h, slab.as_ptr()), 0);
            assert_eq!(tky_ui_raster_get_pixel(h, 1, 0), pixels[1]);
            assert_eq!(tky_ui_raster_get_pixel(h, 1, 1), pixels[3]);

            let written_len = tky_ui_raster_write_png(h, c_path.as_ptr());
            assert!(written_len > 33);

            let Ok(disk_bytes) = fs::read(&tmp_file) else {
                panic!("failed reading written PNG");
            };
            assert_eq!(disk_bytes.len() as i64, written_len);
            assert_eq!(&disk_bytes[..8], b"\x89PNG\r\n\x1a\n");
            let _ = fs::remove_file(&tmp_file);

            assert_eq!(tky_ui_raster_destroy(h), 0);
        }
    }

    #[test]
    fn rejects_invalid_raster_inputs() {
        let _guard = handle_test_guard();
        let before = unsafe { tky_ui_raster_active_handles() };
        unsafe {
            assert_eq!(tky_ui_raster_create(0, 10), -1);
            assert_eq!(tky_ui_raster_create(10, 8193), -1);
            let h = tky_ui_raster_create(4, 4);
            assert_eq!(tky_ui_raster_clear(h, -1), -1);
            assert_eq!(tky_ui_raster_clear(h, 0x1_0000_0000), -1);
            assert_eq!(
                tky_ui_raster_fill_rect(h, TestSlab::new_i64(&[1, 2, 3]).as_ptr()),
                -1
            );
            assert_eq!(
                tky_ui_raster_blit_rgba_slab(h, TestSlab::new_i64(&[0; 15]).as_ptr()),
                -1
            );
            assert_eq!(
                tky_ui_raster_draw_text_box(
                    h,
                    TestSlab::new_i64(&[0; 7]).as_ptr(),
                    core::ptr::null()
                ),
                -1
            );
            assert_eq!(tky_ui_raster_write_png(h, core::ptr::null()), -1);
            assert_eq!(tky_ui_raster_destroy(h), 0);
            assert_eq!(tky_ui_raster_destroy(h), -1);
            assert_eq!(tky_ui_raster_active_handles(), before);
        }
    }

    #[test]
    fn invalid_handles_and_incomplete_inputs_leave_canvas_intact() {
        let _guard = handle_test_guard();
        unsafe {
            let handle = tky_ui_raster_create(2, 2);
            assert!(handle > 0);
            let before = tky_ui_raster_checksum(handle);
            let slab = TestSlab::new_i64(&[0, 0, 2, 2, 0, 0, 0, 0]);
            let ptr = slab.as_ptr();
            let null = std::ptr::null();
            for value in [
                tky_ui_raster_destroy(0),
                tky_ui_raster_clear(0, 0),
                tky_ui_raster_clear(i64::MAX, 0),
                tky_ui_raster_clear(handle, -1),
                tky_ui_raster_fill_rect(0, ptr),
                tky_ui_raster_fill_rect(handle, null),
                tky_ui_raster_draw_text_box(0, ptr, c"x".as_ptr()),
                tky_ui_raster_draw_text_box(handle, null, c"x".as_ptr()),
                tky_ui_raster_draw_text_box(handle, ptr, std::ptr::null()),
                tky_ui_raster_draw_text_box(i64::MAX, ptr, c"x".as_ptr()),
                tky_ui_raster_blit_rgba_slab(0, ptr),
                tky_ui_raster_blit_rgba_slab(handle, null),
                tky_ui_raster_get_pixel(0, 0, 0),
                tky_ui_raster_checksum(0),
                tky_ui_raster_write_png(0, c"".as_ptr()),
                tky_ui_raster_write_png(handle, c"".as_ptr()),
            ] {
                assert_eq!(value, ERR_INVALID);
            }
            assert_eq!(
                tky_ui_raster_png_bin(handle, std::ptr::null_mut(), std::ptr::null_mut()),
                -1
            );
            assert_eq!(tky_ui_raster_checksum(handle), before);
            assert_eq!(tky_ui_raster_destroy(handle), STATUS_OK);
        }
        assert_eq!(glyph_5x7(255), UNKNOWN_GLYPH);
    }
}
