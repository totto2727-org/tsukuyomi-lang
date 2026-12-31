//! Shared pure-Rust stateless offscreen rendering and image processing core.
//!
//! Zero OS/filesystem I/O, zero system font probing, zero direct `tiny-skia`
//! dependency (uses `resvg::tiny_skia`), and full `wasm32-unknown-unknown`
//! compatibility. All three Tsukuyomi wrapper artifacts (`libtky_ui_offscreen_bridge.a`,
//! `image.component.wasm`, and `image.core.wasm`) delegate directly to this crate.

pub mod canvas;
pub mod codec;
pub mod envelope;
pub mod svg;

pub const MIN_DIM: u32 = 1;
pub const MAX_DIM: u32 = 8192;
pub const MAX_PIXELS: u64 = 4 * 1024 * 1024;

const FNV_OFFSET_BASIS: u64 = 0xCBF2_9CE4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01B3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageFormatKind {
    Png,
    Jpeg,
    WebP,
    Gif,
    Bmp,
    Ico,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputFormat {
    Rgba8,
    Png,
}

impl OutputFormat {
    pub fn from_code(code: u32) -> Result<Self, OffscreenError> {
        match code {
            0 => Ok(Self::Rgba8),
            1 => Ok(Self::Png),
            _ => Err(OffscreenError::new(
                ErrorKind::UnsupportedFormat,
                format!("unsupported output format code: {code}"),
            )),
        }
    }

    pub fn code(self) -> u32 {
        match self {
            Self::Rgba8 => 0,
            Self::Png => 1,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    InvalidDimensions,
    PixelBudgetExceeded,
    InvalidBufferLength,
    UnsupportedFormat,
    DecodeFailed,
    EncodeFailed,
    ResizeFailed,
    SvgParseFailed,
    RenderFailed,
    InvalidWire,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OffscreenError {
    kind: ErrorKind,
    message: String,
}

impl OffscreenError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub fn kind(&self) -> ErrorKind {
        self.kind
    }

    pub fn message(&self) -> &str {
        &self.message
    }
}

impl core::fmt::Display for OffscreenError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for OffscreenError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Dimensions {
    width: u32,
    height: u32,
}

impl Dimensions {
    pub fn new(width: u32, height: u32) -> Result<Self, OffscreenError> {
        if !(MIN_DIM..=MAX_DIM).contains(&width) || !(MIN_DIM..=MAX_DIM).contains(&height) {
            return Err(OffscreenError::new(
                ErrorKind::InvalidDimensions,
                "image dimensions must be within 1..=8192",
            ));
        }
        if !within_pixel_budget(width, height) {
            return Err(OffscreenError::new(
                ErrorKind::PixelBudgetExceeded,
                "image pixel count exceeds 4,194,304 limit",
            ));
        }
        Ok(Self { width, height })
    }

    pub fn from_scaled(logical_w: u32, logical_h: u32, scale: f64) -> Result<Self, OffscreenError> {
        if !scale.is_finite() || scale <= 0.0 {
            return Err(OffscreenError::new(
                ErrorKind::InvalidDimensions,
                "scale must be finite and positive",
            ));
        }
        let _logical = Self::new(logical_w, logical_h)?;
        let pw = (f64::from(logical_w) * scale).ceil();
        let ph = (f64::from(logical_h) * scale).ceil();
        if !pw.is_finite() || !ph.is_finite() || pw < 1.0 || ph < 1.0 {
            return Err(OffscreenError::new(
                ErrorKind::InvalidDimensions,
                "scaled dimensions must be finite and positive",
            ));
        }
        if pw > f64::from(MAX_DIM) || ph > f64::from(MAX_DIM) {
            return Err(OffscreenError::new(
                ErrorKind::InvalidDimensions,
                "scaled dimensions exceed 8192",
            ));
        }
        Self::new(pw as u32, ph as u32)
    }

    pub fn width(self) -> u32 {
        self.width
    }

    pub fn height(self) -> u32 {
        self.height
    }

    pub fn byte_len(self) -> Result<usize, OffscreenError> {
        (self.width as usize)
            .checked_mul(self.height as usize)
            .and_then(|px| px.checked_mul(4))
            .ok_or_else(|| {
                OffscreenError::new(ErrorKind::InvalidBufferLength, "RGBA buffer length overflow")
            })
    }
}

pub fn within_pixel_budget(width: u32, height: u32) -> bool {
    u64::from(width) * u64::from(height) <= MAX_PIXELS
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RgbaImage {
    dims: Dimensions,
    pixels: Vec<u8>,
}

impl RgbaImage {
    pub fn new(width: u32, height: u32, pixels: Vec<u8>) -> Result<Self, OffscreenError> {
        let dims = Dimensions::new(width, height)?;
        let expected = dims.byte_len()?;
        if pixels.len() != expected {
            return Err(OffscreenError::new(
                ErrorKind::InvalidBufferLength,
                "RGBA pixel buffer length does not match width * height * 4",
            ));
        }
        Ok(Self { dims, pixels })
    }

    pub fn width(&self) -> u32 {
        self.dims.width()
    }

    pub fn height(&self) -> u32 {
        self.dims.height()
    }

    pub fn dims(&self) -> Dimensions {
        self.dims
    }

    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    pub fn into_parts(self) -> (u32, u32, Vec<u8>) {
        (self.dims.width(), self.dims.height(), self.pixels)
    }
}

pub(crate) fn straight_bytes(p: resvg::tiny_skia::PremultipliedColorU8) -> [u8; 4] {
    let c = p.demultiply();
    [c.red(), c.green(), c.blue(), c.alpha()]
}

pub(crate) fn rgba_from_pixmap(pixmap: &resvg::tiny_skia::Pixmap) -> Result<RgbaImage, OffscreenError> {
    let bytes: Vec<u8> = pixmap
        .pixels()
        .iter()
        .copied()
        .flat_map(straight_bytes)
        .collect();
    RgbaImage::new(pixmap.width(), pixmap.height(), bytes)
}

/// Deterministic positive 63-bit FNV-1a checksum over arbitrary bytes.
pub fn fnv1a_checksum_63(bytes: &[u8]) -> i64 {
    let hash = bytes.iter().fold(FNV_OFFSET_BASIS, |h, &b| {
        (h ^ u64::from(b)).wrapping_mul(FNV_PRIME)
    });
    (hash & i64::MAX as u64) as i64
}

pub fn format_rgba_output(img: &RgbaImage, format: OutputFormat) -> Result<Vec<u8>, OffscreenError> {
    match format {
        OutputFormat::Rgba8 => Ok(img.pixels().to_vec()),
        OutputFormat::Png => codec::encode_png(img.width(), img.height(), img.pixels()),
    }
}

#[cfg(test)]
pub(crate) mod test_util {
    fn sfnt_checksum(data: &[u8]) -> u32 {
        let mut sum: u32 = 0;
        let mut i = 0;
        while i < data.len() {
            let b0 = data[i];
            let b1 = if i + 1 < data.len() { data[i + 1] } else { 0 };
            let b2 = if i + 2 < data.len() { data[i + 2] } else { 0 };
            let b3 = if i + 3 < data.len() { data[i + 3] } else { 0 };
            sum = sum.wrapping_add(u32::from_be_bytes([b0, b1, b2, b3]));
            i += 4;
        }
        sum
    }

    fn push_u16(buf: &mut Vec<u8>, v: u16) {
        buf.extend_from_slice(&v.to_be_bytes());
    }

    fn push_i16(buf: &mut Vec<u8>, v: i16) {
        buf.extend_from_slice(&v.to_be_bytes());
    }

    fn push_u32(buf: &mut Vec<u8>, v: u32) {
        buf.extend_from_slice(&v.to_be_bytes());
    }

    /// Build a compact deterministic TrueType font (family `"TkyTest"`) where
    /// printable ASCII `0x21..=0x7E` maps to a solid rectangular glyph.
    pub(crate) fn build_minimal_test_ttf() -> Vec<u8> {
        let mut head = Vec::with_capacity(54);
        push_u32(&mut head, 0x0001_0000);
        push_u32(&mut head, 0x0001_0000);
        push_u32(&mut head, 0);
        push_u32(&mut head, 0x5F0F_3CF5);
        push_u16(&mut head, 0x000B);
        push_u16(&mut head, 1000);
        head.extend_from_slice(&[0u8; 16]);
        push_i16(&mut head, 0);
        push_i16(&mut head, 0);
        push_i16(&mut head, 450);
        push_i16(&mut head, 700);
        push_u16(&mut head, 0);
        push_u16(&mut head, 8);
        push_i16(&mut head, 2);
        push_i16(&mut head, 0);
        push_i16(&mut head, 0);

        let mut hhea = Vec::with_capacity(36);
        push_u32(&mut hhea, 0x0001_0000);
        push_i16(&mut hhea, 800);
        push_i16(&mut hhea, -200);
        push_i16(&mut hhea, 0);
        push_u16(&mut hhea, 500);
        push_i16(&mut hhea, 0);
        push_i16(&mut hhea, 0);
        push_i16(&mut hhea, 450);
        push_i16(&mut hhea, 1);
        push_i16(&mut hhea, 0);
        push_i16(&mut hhea, 0);
        hhea.extend_from_slice(&[0u8; 8]);
        push_i16(&mut hhea, 0);
        push_u16(&mut hhea, 2);

        let mut hmtx = Vec::with_capacity(8);
        push_u16(&mut hmtx, 500);
        push_i16(&mut hmtx, 0);
        push_u16(&mut hmtx, 500);
        push_i16(&mut hmtx, 50);

        let mut maxp = Vec::with_capacity(32);
        push_u32(&mut maxp, 0x0001_0000);
        push_u16(&mut maxp, 2);
        push_u16(&mut maxp, 4);
        push_u16(&mut maxp, 1);
        maxp.resize(32, 0);

        let mut glyf = Vec::with_capacity(36);
        push_i16(&mut glyf, 1);
        push_i16(&mut glyf, 50);
        push_i16(&mut glyf, 0);
        push_i16(&mut glyf, 450);
        push_i16(&mut glyf, 700);
        push_u16(&mut glyf, 3);
        push_u16(&mut glyf, 0);
        glyf.extend_from_slice(&[0x01, 0x01, 0x01, 0x01]);
        push_i16(&mut glyf, 50);
        push_i16(&mut glyf, 0);
        push_i16(&mut glyf, 400);
        push_i16(&mut glyf, 0);
        push_i16(&mut glyf, 0);
        push_i16(&mut glyf, 700);
        push_i16(&mut glyf, 0);
        push_i16(&mut glyf, -700);
        while !glyf.len().is_multiple_of(4) {
            glyf.push(0);
        }

        let mut loca = Vec::with_capacity(6);
        push_u16(&mut loca, 0);
        push_u16(&mut loca, 0);
        push_u16(&mut loca, (glyf.len() / 2) as u16);

        let glyph_count = (0x007Eu16 - 0x0021u16 + 1) as usize;
        let seg_count: u16 = 3;
        let mut subtable = Vec::new();
        push_u16(&mut subtable, 4);
        let subtable_len = 16 + seg_count as usize * 8 + glyph_count * 2;
        push_u16(&mut subtable, subtable_len as u16);
        push_u16(&mut subtable, 0);
        push_u16(&mut subtable, seg_count * 2);
        push_u16(&mut subtable, 4);
        push_u16(&mut subtable, 1);
        push_u16(&mut subtable, seg_count * 2 - 4);
        push_u16(&mut subtable, 0x0020);
        push_u16(&mut subtable, 0x007E);
        push_u16(&mut subtable, 0xFFFF);
        push_u16(&mut subtable, 0);
        push_u16(&mut subtable, 0x0020);
        push_u16(&mut subtable, 0x0021);
        push_u16(&mut subtable, 0xFFFF);
        push_u16(&mut subtable, 0xFFE0);
        push_u16(&mut subtable, 0);
        push_u16(&mut subtable, 1);
        push_u16(&mut subtable, 0);
        push_u16(&mut subtable, 4);
        push_u16(&mut subtable, 0);
        for _ in 0..glyph_count {
            push_u16(&mut subtable, 1);
        }
        assert_eq!(subtable.len(), subtable_len);

        let mut cmap = Vec::new();
        push_u16(&mut cmap, 0);
        push_u16(&mut cmap, 1);
        push_u16(&mut cmap, 3);
        push_u16(&mut cmap, 1);
        push_u32(&mut cmap, 12);
        cmap.extend_from_slice(&subtable);

        let mut os2 = Vec::with_capacity(86);
        push_u16(&mut os2, 1);
        push_i16(&mut os2, 500);
        push_u16(&mut os2, 400);
        push_u16(&mut os2, 5);
        push_u16(&mut os2, 0);
        push_i16(&mut os2, 500);
        push_i16(&mut os2, 500);
        push_i16(&mut os2, 0);
        push_i16(&mut os2, 100);
        push_i16(&mut os2, 500);
        push_i16(&mut os2, 500);
        push_i16(&mut os2, 0);
        push_i16(&mut os2, 300);
        push_i16(&mut os2, 50);
        push_i16(&mut os2, 300);
        push_i16(&mut os2, 0);
        os2.extend_from_slice(&[0u8; 10]);
        push_u32(&mut os2, 1);
        push_u32(&mut os2, 0);
        push_u32(&mut os2, 0);
        push_u32(&mut os2, 0);
        os2.extend_from_slice(b"TEST");
        push_u16(&mut os2, 0x0040);
        push_u16(&mut os2, 0x0020);
        push_u16(&mut os2, 0x007E);
        push_i16(&mut os2, 800);
        push_i16(&mut os2, -200);
        push_i16(&mut os2, 0);
        push_u16(&mut os2, 800);
        push_u16(&mut os2, 200);
        push_u32(&mut os2, 1);
        push_u32(&mut os2, 0);

        let name_entries: &[(u16, &str)] = &[
            (1, "TkyTest"),
            (2, "Regular"),
            (4, "TkyTest"),
            (6, "TkyTest"),
        ];
        let mut str_store = Vec::new();
        let mut name_records = Vec::new();
        for &(name_id, text) in name_entries {
            let off = str_store.len() as u16;
            for ch in text.encode_utf16() {
                push_u16(&mut str_store, ch);
            }
            let len = str_store.len() as u16 - off;
            name_records.push((name_id, len, off));
        }
        let mut name = Vec::new();
        push_u16(&mut name, 0);
        push_u16(&mut name, name_records.len() as u16);
        push_u16(&mut name, (6 + name_records.len() * 12) as u16);
        for (name_id, len, off) in name_records {
            push_u16(&mut name, 3);
            push_u16(&mut name, 1);
            push_u16(&mut name, 0x0409);
            push_u16(&mut name, name_id);
            push_u16(&mut name, len);
            push_u16(&mut name, off);
        }
        name.extend_from_slice(&str_store);

        let mut post = Vec::with_capacity(32);
        push_u32(&mut post, 0x0003_0000);
        post.resize(32, 0);

        let mut tables: Vec<([u8; 4], Vec<u8>)> = vec![
            (*b"OS/2", os2),
            (*b"cmap", cmap),
            (*b"glyf", glyf),
            (*b"head", head),
            (*b"hhea", hhea),
            (*b"hmtx", hmtx),
            (*b"loca", loca),
            (*b"maxp", maxp),
            (*b"name", name),
            (*b"post", post),
        ];

        let num_tables = tables.len() as u16;
        let header_size = 12 + tables.len() * 16;
        let mut out = vec![0u8; header_size];
        out[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        out[4..6].copy_from_slice(&num_tables.to_be_bytes());
        out[6..8].copy_from_slice(&128u16.to_be_bytes());
        out[8..10].copy_from_slice(&3u16.to_be_bytes());
        out[10..12].copy_from_slice(&(num_tables * 16 - 128).to_be_bytes());

        let mut head_offset = 0usize;
        for (idx, (tag, data)) in tables.iter_mut().enumerate() {
            let offset = out.len();
            if tag == b"head" {
                head_offset = offset;
            }
            let len = data.len() as u32;
            let csum = sfnt_checksum(data);
            out.extend_from_slice(data);
            while !out.len().is_multiple_of(4) {
                out.push(0);
            }
            let rec = 12 + idx * 16;
            out[rec..rec + 4].copy_from_slice(tag);
            out[rec + 4..rec + 8].copy_from_slice(&csum.to_be_bytes());
            out[rec + 8..rec + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            out[rec + 12..rec + 16].copy_from_slice(&len.to_be_bytes());
        }

        let adj = 0xB1B0_AFBAu32.wrapping_sub(sfnt_checksum(&out));
        out[head_offset + 8..head_offset + 12].copy_from_slice(&adj.to_be_bytes());
        out
    }
}
