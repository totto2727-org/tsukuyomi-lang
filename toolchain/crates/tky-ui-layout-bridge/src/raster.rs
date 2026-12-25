//! Software RGBA8 rasterizer, 5x7 ASCII bitmap text renderer, and PNG export C-ABI.

use core::ffi::c_char;
use core::sync::atomic::{AtomicU64, Ordering};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::png_enc::{encode_rgba8, RgbaFrame};
use crate::{read_c_str, read_i64_slab, HandleId, HandleTable, TkyUiSlabHeader};

const ERR_INVALID: i64 = -1;
const STATUS_OK: i64 = 0;
const MIN_DIM: i64 = 1;
const MAX_DIM: i64 = 8192;
const FNV_OFFSET_BASIS: u64 = 0xCBF2_9CE4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01B3;
const GLYPH_WIDTH: i64 = 5;
const GLYPH_HEIGHT: i64 = 7;
const GLYPH_ADVANCE_X: i64 = 6;
const GLYPH_ADVANCE_Y: i64 = 8;

static RASTER_TABLES: HandleTable<RasterCanvas> = HandleTable::new();
static TMP_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

/// Validated canvas dimensions constrained to `1..=8192` on each axis.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
struct CanvasDims {
    width: u32,
    height: u32,
}

impl CanvasDims {
    fn try_new(width: i64, height: i64) -> Option<Self> {
        if !(MIN_DIM..=MAX_DIM).contains(&width) || !(MIN_DIM..=MAX_DIM).contains(&height) {
            return None;
        }
        Some(Self {
            width: u32::try_from(width).ok()?,
            height: u32::try_from(height).ok()?,
        })
    }

    fn pixel_count(self) -> Option<usize> {
        (self.width as usize).checked_mul(self.height as usize)
    }

    fn byte_len(self) -> Option<usize> {
        self.pixel_count()?.checked_mul(4)
    }
}

/// Straight-alpha 8-bit RGBA color decoded from packed `0xRRGGBBAA`.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
struct RgbaColor {
    r: u8,
    g: u8,
    b: u8,
    a: u8,
}

impl RgbaColor {
    fn try_from_packed(packed: i64) -> Option<Self> {
        let bits = u32::try_from(packed).ok()?;
        Some(Self {
            r: ((bits >> 24) & 0xFF) as u8,
            g: ((bits >> 16) & 0xFF) as u8,
            b: ((bits >> 8) & 0xFF) as u8,
            a: (bits & 0xFF) as u8,
        })
    }

    fn from_bytes(bytes: [u8; 4]) -> Self {
        Self {
            r: bytes[0],
            g: bytes[1],
            b: bytes[2],
            a: bytes[3],
        }
    }

    fn to_bytes(self) -> [u8; 4] {
        [self.r, self.g, self.b, self.a]
    }

    fn to_packed(self) -> i64 {
        ((i64::from(self.r)) << 24)
            | ((i64::from(self.g)) << 16)
            | ((i64::from(self.b)) << 8)
            | i64::from(self.a)
    }

    /// Porter-Duff source-over composite of `self` over `dst` using integer math.
    fn blend_over(self, dst: Self) -> Self {
        if self.a == 0 {
            return dst;
        }
        if self.a == 255 || dst.a == 0 {
            return self;
        }
        let sa = u32::from(self.a);
        let da = u32::from(dst.a);
        let inv_sa = 255 - sa;
        let out_a = sa + (da * inv_sa + 127) / 255;
        if out_a == 0 {
            return Self::from_bytes([0, 0, 0, 0]);
        }
        let denom = out_a * 255;
        let blend_ch = |sc: u8, dc: u8| -> u8 {
            let num = u32::from(sc) * sa * 255 + u32::from(dc) * da * inv_sa + denom / 2;
            (num / denom).min(255) as u8
        };
        Self::from_bytes([
            blend_ch(self.r, dst.r),
            blend_ch(self.g, dst.g),
            blend_ch(self.b, dst.b),
            out_a.min(255) as u8,
        ])
    }
}

#[derive(Copy, Clone, Debug)]
struct ClipRect {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,
}

#[derive(Copy, Clone, Debug)]
struct RectOp {
    x: i64,
    y: i64,
    w: i64,
    h: i64,
    color: RgbaColor,
}

impl RectOp {
    fn try_from_chunk(chunk: &[i64]) -> Option<Self> {
        if chunk.len() != 5 {
            return None;
        }
        Some(Self {
            x: chunk[0],
            y: chunk[1],
            w: chunk[2],
            h: chunk[3],
            color: RgbaColor::try_from_packed(chunk[4])?,
        })
    }

    fn clip_to(self, dims: CanvasDims) -> Option<ClipRect> {
        if self.w <= 0 || self.h <= 0 {
            return None;
        }
        let x1_i128 = i128::from(self.x) + i128::from(self.w);
        let y1_i128 = i128::from(self.y) + i128::from(self.h);
        let max_x = i128::from(dims.width);
        let max_y = i128::from(dims.height);
        let x0 = i128::from(self.x).clamp(0, max_x) as usize;
        let y0 = i128::from(self.y).clamp(0, max_y) as usize;
        let x1 = x1_i128.clamp(0, max_x) as usize;
        let y1 = y1_i128.clamp(0, max_y) as usize;
        if x0 >= x1 || y0 >= y1 {
            return None;
        }
        Some(ClipRect { x0, y0, x1, y1 })
    }
}

#[derive(Copy, Clone, Debug)]
struct TextBoxSpec {
    x: i64,
    y: i64,
    w: i64,
    h: i64,
    fg: RgbaColor,
    bg: RgbaColor,
    pad_x: i64,
    pad_y: i64,
}

impl TextBoxSpec {
    fn try_from_slab(slab: &[i64]) -> Option<Self> {
        if slab.len() < 8 {
            return None;
        }
        let pad_x = slab[6];
        let pad_y = slab[7];
        if pad_x < 0 || pad_y < 0 {
            return None;
        }
        Some(Self {
            x: slab[0],
            y: slab[1],
            w: slab[2],
            h: slab[3],
            fg: RgbaColor::try_from_packed(slab[4])?,
            bg: RgbaColor::try_from_packed(slab[5])?,
            pad_x,
            pad_y,
        })
    }
}

struct GlyphDrawParams {
    glyph: [u8; 7],
    origin_x: i64,
    origin_y: i64,
    clip: ClipRect,
    fg: RgbaColor,
}

struct RasterCanvas {
    dims: CanvasDims,
    pixels: Vec<u8>,
    cached_png: Option<Vec<u8>>,
}

impl RasterCanvas {
    fn try_new(width: i64, height: i64) -> Option<Self> {
        let dims = CanvasDims::try_new(width, height)?;
        let byte_len = dims.byte_len()?;
        Some(Self {
            dims,
            pixels: vec![0u8; byte_len],
            cached_png: None,
        })
    }

    fn clear(&mut self, color: RgbaColor) {
        let bytes = color.to_bytes();
        for px in self.pixels.chunks_exact_mut(4) {
            px.copy_from_slice(&bytes);
        }
        self.cached_png = None;
    }

    fn pixel_offset(&self, x: usize, y: usize) -> usize {
        (y * (self.dims.width as usize) + x) * 4
    }

    fn blend_pixel(&mut self, x: usize, y: usize, color: RgbaColor) {
        let offset = self.pixel_offset(x, y);
        let dst = RgbaColor::from_bytes([
            self.pixels[offset],
            self.pixels[offset + 1],
            self.pixels[offset + 2],
            self.pixels[offset + 3],
        ]);
        let blended = color.blend_over(dst).to_bytes();
        self.pixels[offset..offset + 4].copy_from_slice(&blended);
    }

    fn fill_clipped(&mut self, clip: ClipRect, color: RgbaColor) {
        if color.a == 0 {
            return;
        }
        for y in clip.y0..clip.y1 {
            for x in clip.x0..clip.x1 {
                self.blend_pixel(x, y, color);
            }
        }
    }

    fn fill_rects(&mut self, raw: &[i64]) -> Option<()> {
        if !raw.len().is_multiple_of(5) {
            return None;
        }
        let mut ops = Vec::with_capacity(raw.len() / 5);
        for chunk in raw.chunks_exact(5) {
            ops.push(RectOp::try_from_chunk(chunk)?);
        }
        for op in ops {
            if let Some(clip) = op.clip_to(self.dims) {
                self.fill_clipped(clip, op.color);
            }
        }
        self.cached_png = None;
        Some(())
    }

    fn draw_glyph(&mut self, params: &GlyphDrawParams) {
        for row in 0..GLYPH_HEIGHT {
            let bits = params.glyph[row as usize];
            let py = params.origin_y + row;
            if py < params.clip.y0 as i64 || py >= params.clip.y1 as i64 {
                continue;
            }
            for col in 0..GLYPH_WIDTH {
                let mask = 1u8 << (GLYPH_WIDTH - 1 - col);
                if (bits & mask) == 0 {
                    continue;
                }
                let px = params.origin_x + col;
                if px >= params.clip.x0 as i64 && px < params.clip.x1 as i64 {
                    self.blend_pixel(px as usize, py as usize, params.fg);
                }
            }
        }
    }

    fn draw_text_box(&mut self, spec: TextBoxSpec, text: &str) {
        let box_rect = RectOp {
            x: spec.x,
            y: spec.y,
            w: spec.w,
            h: spec.h,
            color: spec.bg,
        };
        let Some(clip) = box_rect.clip_to(self.dims) else {
            self.cached_png = None;
            return;
        };
        if spec.bg.a > 0 {
            self.fill_clipped(clip, spec.bg);
        }

        let start_x = spec.x.saturating_add(spec.pad_x);
        let mut cursor_x = start_x;
        let mut cursor_y = spec.y.saturating_add(spec.pad_y);

        for byte in text.bytes() {
            match byte {
                b'\r' => continue,
                b'\n' => {
                    cursor_x = start_x;
                    cursor_y = cursor_y.saturating_add(GLYPH_ADVANCE_Y);
                }
                ch => {
                    let glyph = glyph_5x7(ch);
                    self.draw_glyph(&GlyphDrawParams {
                        glyph,
                        origin_x: cursor_x,
                        origin_y: cursor_y,
                        clip,
                        fg: spec.fg,
                    });
                    cursor_x = cursor_x.saturating_add(GLYPH_ADVANCE_X);
                }
            }
        }
        self.cached_png = None;
    }

    fn blit_rgba_slab(&mut self, raw: &[i64]) -> Option<()> {
        let expected_pixels = self.dims.pixel_count()?;
        if raw.len() != expected_pixels {
            return None;
        }
        let mut staging = Vec::with_capacity(self.pixels.len());
        for &packed in raw {
            let color = RgbaColor::try_from_packed(packed)?;
            staging.extend_from_slice(&color.to_bytes());
        }
        self.pixels = staging;
        self.cached_png = None;
        Some(())
    }

    fn get_pixel(&self, x: i64, y: i64) -> Option<RgbaColor> {
        if x < 0 || y < 0 || x >= i64::from(self.dims.width) || y >= i64::from(self.dims.height) {
            return None;
        }
        let offset = self.pixel_offset(x as usize, y as usize);
        Some(RgbaColor::from_bytes([
            self.pixels[offset],
            self.pixels[offset + 1],
            self.pixels[offset + 2],
            self.pixels[offset + 3],
        ]))
    }

    fn checksum_fnv1a_63(&self) -> i64 {
        let mut hash = FNV_OFFSET_BASIS;
        for &byte in &self.pixels {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(FNV_PRIME);
        }
        (hash & 0x7FFF_FFFF_FFFF_FFFF) as i64
    }

    fn encode_png(&mut self) -> Option<&[u8]> {
        let frame = RgbaFrame::try_new(self.dims.width, self.dims.height, &self.pixels)?;
        let encoded = encode_rgba8(&frame)?;
        self.cached_png = Some(encoded);
        self.cached_png.as_deref()
    }

    fn ensure_png(&mut self) -> Option<&[u8]> {
        if self.cached_png.is_none() {
            return self.encode_png();
        }
        self.cached_png.as_deref()
    }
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

pub(crate) fn insert_rgba_canvas(width: u32, height: u32, pixels: Vec<u8>) -> Option<i64> {
    let dims = CanvasDims::try_new(i64::from(width), i64::from(height))?;
    if pixels.len() != dims.byte_len()? {
        return None;
    }
    let canvas = RasterCanvas {
        dims,
        pixels,
        cached_png: None,
    };
    RASTER_TABLES.insert(canvas).map(HandleId::as_raw)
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
    let Some(canvas) = RasterCanvas::try_new(width, height) else {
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
    let Some(color) = RgbaColor::try_from_packed(rgba) else {
        return ERR_INVALID;
    };
    match RASTER_TABLES.with_mut(id, |canvas| canvas.clear(color)) {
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
    match RASTER_TABLES.with_mut(id, |canvas| canvas.fill_rects(raw)) {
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
    let Some(spec) = TextBoxSpec::try_from_slab(raw_box) else {
        return ERR_INVALID;
    };
    let Some(text_str) = read_c_str(text) else {
        return ERR_INVALID;
    };
    match RASTER_TABLES.with_mut(id, |canvas| canvas.draw_text_box(spec, text_str)) {
        Some(()) => STATUS_OK,
        None => ERR_INVALID,
    }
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
    match RASTER_TABLES.with_mut(id, |canvas| canvas.blit_rgba_slab(raw)) {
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
            canvas.get_pixel(x, y).map(RgbaColor::to_packed)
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
        .with(id, RasterCanvas::checksum_fnv1a_63)
        .unwrap_or(ERR_INVALID)
}

/// Encode the canvas as an RGBA8 PNG, cache the bytes on the handle, and return byte length.
///
/// # Safety
/// Safe to call with any integer handle value; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_encode_png(handle: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .with_mut(id, |canvas| {
            canvas
                .encode_png()
                .and_then(|bytes| i64::try_from(bytes.len()).ok())
        })
        .flatten()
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
    let png = HandleId::try_from_raw(handle).and_then(|id| {
        RASTER_TABLES.with(id, |canvas| {
            let frame = RgbaFrame::try_new(canvas.dims.width, canvas.dims.height, &canvas.pixels)?;
            encode_rgba8(&frame)
        })?
    });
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

/// Return byte `index` (`0..=255`) from the cached PNG buffer, or `-1` if absent or out of bounds.
///
/// # Safety
/// Safe to call with any integer values; no pointers are dereferenced.
#[no_mangle]
pub unsafe extern "C" fn tky_ui_raster_png_byte_at(handle: i64, index: i64) -> i64 {
    let Some(id) = HandleId::try_from_raw(handle) else {
        return ERR_INVALID;
    };
    let Ok(idx) = usize::try_from(index) else {
        return ERR_INVALID;
    };
    RASTER_TABLES
        .with(id, |canvas| {
            canvas
                .cached_png
                .as_deref()
                .and_then(|bytes| bytes.get(idx).copied())
                .map(i64::from)
        })
        .flatten()
        .unwrap_or(ERR_INVALID)
}

/// Encode the canvas to PNG if uncached and write it atomically to `path`, returning byte length.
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
        .with_mut(id, |canvas| {
            let bytes = canvas.ensure_png()?;
            write_atomic(target, bytes)?;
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
            assert_eq!(tky_ui_raster_encode_png(h), len as i64);
            let expected: Vec<_> = (0..len)
                .map(|i| tky_ui_raster_png_byte_at(h, i as i64) as u8)
                .collect();
            assert_eq!(tky_ui_raster_destroy(h), STATUS_OK);
            assert_eq!(std::slice::from_raw_parts(ptr, len), expected);
            assert_eq!(tky_ui_raster_png_bin(h, &mut ptr, &mut len), -1);
            assert!(ptr.is_null());
            assert_eq!(len, 0);
        }
    }

    #[test]
    fn mutation_invalidates_png_and_destroy_rejects_stale_handles() {
        let _guard = handle_test_guard();
        unsafe {
            let baseline = tky_ui_raster_active_handles();
            let handle = tky_ui_raster_create(1, 1);
            assert!(handle > 0);
            assert_eq!(tky_ui_raster_active_handles(), baseline + 1);
            let size = tky_ui_raster_encode_png(handle);
            assert!(size > 0);
            assert_eq!(tky_ui_raster_png_byte_at(handle, 0), 0x89);
            assert_eq!(tky_ui_raster_png_byte_at(handle, size), ERR_INVALID);
            assert_eq!(tky_ui_raster_clear(handle, pack(1, 2, 3, 255)), STATUS_OK);
            assert_eq!(tky_ui_raster_png_byte_at(handle, 0), ERR_INVALID);
            assert!(tky_ui_raster_encode_png(handle) > 0);
            assert_eq!(tky_ui_raster_destroy(handle), STATUS_OK);
            assert_eq!(tky_ui_raster_destroy(handle), ERR_INVALID);
            assert_eq!(tky_ui_raster_encode_png(handle), ERR_INVALID);
            assert_eq!(tky_ui_raster_active_handles(), baseline);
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
            let Some(c) = RgbaColor::try_from_packed(blended) else {
                panic!("blended pixel should decode");
            };
            assert_eq!(c.r, 128);
            assert_eq!(c.g, 0);
            assert_eq!(c.b, 127);
            assert_eq!(c.a, 255);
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
            assert_eq!(tky_ui_raster_png_byte_at(h, 0), -1); // not yet encoded
            assert_eq!(tky_ui_raster_blit_rgba_slab(h, slab.as_ptr()), 0);
            assert_eq!(tky_ui_raster_get_pixel(h, 1, 0), pixels[1]);
            assert_eq!(tky_ui_raster_get_pixel(h, 1, 1), pixels[3]);

            let encoded_len = tky_ui_raster_encode_png(h);
            assert!(encoded_len > 33);
            assert_eq!(tky_ui_raster_png_byte_at(h, 0), 0x89);
            assert_eq!(tky_ui_raster_png_byte_at(h, 1), i64::from(b'P'));
            assert_eq!(tky_ui_raster_png_byte_at(h, 2), i64::from(b'N'));
            assert_eq!(tky_ui_raster_png_byte_at(h, 3), i64::from(b'G'));
            assert_eq!(tky_ui_raster_png_byte_at(h, encoded_len), -1);

            let written_len = tky_ui_raster_write_png(h, c_path.as_ptr());
            assert_eq!(written_len, encoded_len);

            let Ok(disk_bytes) = fs::read(&tmp_file) else {
                panic!("failed reading written PNG");
            };
            assert_eq!(disk_bytes.len() as i64, encoded_len);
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
                tky_ui_raster_encode_png(0),
                tky_ui_raster_png_byte_at(0, 0),
                tky_ui_raster_png_byte_at(handle, -1),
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
