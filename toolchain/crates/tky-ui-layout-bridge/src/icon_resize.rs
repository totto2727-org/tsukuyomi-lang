//! Pure-Rust premultiplied-alpha Lanczos3 icon resizer and PNG decoder C-ABI.
//!
//! Straight-alpha icons store background colour (often black) under transparent
//! pixels. Filtering straight-alpha directly bleeds dark fringes into anti-aliased
//! edges; premultiplying before Lanczos3 filtering and dividing back afterwards
//! preserves straight-alpha edge colours identically to `longbridge/nsh`.

use core::f32::consts::PI;
use core::ffi::c_char;
use std::fs;
use std::path::Path;

use crate::png_enc::{adler32, crc32_bytes, encode_rgba8, RgbaFrame};
use crate::raster::{insert_rgba_canvas, write_atomic};
use crate::{read_c_str, read_i64_slab, TkyUiSlabHeader};

const ERR_INVALID: i64 = -1;
const MIN_DIM: u32 = 1;
const MAX_DIM: u32 = 8192;
const LANCZOS_RADIUS: f32 = 3.0;
const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];

const LENGTH_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131,
    163, 195, 227, 258,
];
const LENGTH_EXTRA: [u8; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13,
    13,
];
const CL_ORDER: [usize; 19] = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
];

// Bound each image, including the horizontal pass for mixed aspect ratios.
fn within_pixel_budget(width: u32, height: u32) -> bool {
    u64::from(width) * u64::from(height) <= 4 * 1024 * 1024
}

fn valid_dim_u32(v: u32) -> bool {
    (MIN_DIM..=MAX_DIM).contains(&v)
}

fn valid_dim_i64(v: i64) -> Option<u32> {
    if !(i64::from(MIN_DIM)..=i64::from(MAX_DIM)).contains(&v) {
        return None;
    }
    u32::try_from(v).ok()
}

fn sinc(x: f32) -> f32 {
    if x == 0.0 {
        1.0
    } else {
        let px = PI * x;
        px.sin() / px
    }
}

fn lanczos3(x: f32) -> f32 {
    let ax = x.abs();
    if ax < LANCZOS_RADIUS {
        sinc(ax) * sinc(ax / LANCZOS_RADIUS)
    } else {
        0.0
    }
}

struct TapWeights {
    start: usize,
    weights: Vec<f32>,
}

fn precompute_taps(src_dim: usize, dst_dim: usize) -> Vec<TapWeights> {
    let ratio = (src_dim as f32) / (dst_dim as f32);
    let filter_scale = ratio.max(1.0);
    let window = LANCZOS_RADIUS * filter_scale;
    let max_idx = (src_dim - 1) as f32;

    let mut taps = Vec::with_capacity(dst_dim);
    for dst_i in 0..dst_dim {
        let center = ((dst_i as f32) + 0.5) * ratio - 0.5;
        let left = (center - window).floor().max(0.0) as usize;
        let right = (center + window).ceil().min(max_idx) as usize;
        let mut weights = Vec::with_capacity(right - left + 1);
        let mut sum = 0.0f32;
        for src_i in left..=right {
            let w = lanczos3(((src_i as f32) - center) / filter_scale);
            weights.push(w);
            sum += w;
        }
        if sum != 0.0 {
            let inv = 1.0 / sum;
            for w in &mut weights {
                *w *= inv;
            }
        }
        taps.push(TapWeights {
            start: left,
            weights,
        });
    }
    taps
}

/// Resizes straight-alpha RGBA8 pixels to `dst_w` x `dst_h` using separable
/// premultiplied-alpha Lanczos3 resampling, preserving straight-alpha edge colours.
pub fn resize_rgba_premultiplied(
    src_w: u32,
    src_h: u32,
    src_rgba: &[u8],
    dst_w: u32,
    dst_h: u32,
) -> Option<Vec<u8>> {
    if !valid_dim_u32(src_w)
        || !valid_dim_u32(src_h)
        || !valid_dim_u32(dst_w)
        || !valid_dim_u32(dst_h)
        || !within_pixel_budget(src_w, src_h)
        || !within_pixel_budget(dst_w, src_h)
        || !within_pixel_budget(dst_w, dst_h)
    {
        return None;
    }
    let sw = src_w as usize;
    let sh = src_h as usize;
    let dw = dst_w as usize;
    let dh = dst_h as usize;
    let expected = sw.checked_mul(sh)?.checked_mul(4)?;
    if src_rgba.len() != expected {
        return None;
    }

    let mut premul = Vec::with_capacity(sw);
    let h_taps = precompute_taps(sw, dw);
    let mut horiz = vec![[0.0f32; 4]; dw.checked_mul(sh)?];
    for (y, row) in src_rgba.chunks_exact(sw * 4).enumerate() {
        premul.clear();
        for chunk in row.chunks_exact(4) {
            let a = f32::from(chunk[3]) / 255.0;
            let r = (f32::from(chunk[0]) / 255.0) * a;
            let g = (f32::from(chunk[1]) / 255.0) * a;
            let b = (f32::from(chunk[2]) / 255.0) * a;
            premul.push([r, g, b, a]);
        }

        let dst_row = &mut horiz[y * dw..(y + 1) * dw];
        for (dst_px, tap) in dst_row.iter_mut().zip(h_taps.iter()) {
            let mut acc = [0.0f32; 4];
            for (offset, &w) in tap.weights.iter().enumerate() {
                let s = premul[tap.start + offset];
                acc[0] += s[0] * w;
                acc[1] += s[1] * w;
                acc[2] += s[2] * w;
                acc[3] += s[3] * w;
            }
            *dst_px = acc;
        }
    }

    let v_taps = precompute_taps(sh, dh);
    let out_len = dw.checked_mul(dh)?.checked_mul(4)?;
    let mut out = Vec::with_capacity(out_len);
    for tap in &v_taps {
        for x in 0..dw {
            let mut acc = [0.0f32; 4];
            for (offset, &w) in tap.weights.iter().enumerate() {
                let s = horiz[(tap.start + offset) * dw + x];
                acc[0] += s[0] * w;
                acc[1] += s[1] * w;
                acc[2] += s[2] * w;
                acc[3] += s[3] * w;
            }
            let a = acc[3].clamp(0.0, 1.0);
            let unpremul = |c: f32| -> u8 {
                let v = if a > 0.0 { c / a } else { 0.0 };
                (v.clamp(0.0, 1.0) * 255.0).round() as u8
            };
            out.push(unpremul(acc[0]));
            out.push(unpremul(acc[1]));
            out.push(unpremul(acc[2]));
            out.push((a * 255.0).round() as u8);
        }
    }
    Some(out)
}

/* ---- Pure-Rust PNG & RFC 1950/1951 Inflate Decoder ---- */

struct BitReader<'a> {
    data: &'a [u8],
    byte_pos: usize,
    bit_buf: u64,
    bit_count: u32,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            byte_pos: 0,
            bit_buf: 0,
            bit_count: 0,
        }
    }

    fn refill(&mut self, needed: u32) -> bool {
        while self.bit_count < needed {
            let Some(&b) = self.data.get(self.byte_pos) else {
                return false;
            };
            self.byte_pos += 1;
            self.bit_buf |= u64::from(b) << self.bit_count;
            self.bit_count += 8;
        }
        true
    }

    fn read_bits(&mut self, count: u32) -> Option<u32> {
        if count == 0 {
            return Some(0);
        }
        if !self.refill(count) {
            return None;
        }
        let mask = (1u64 << count) - 1;
        let val = (self.bit_buf & mask) as u32;
        self.bit_buf >>= count;
        self.bit_count -= count;
        Some(val)
    }

    fn align_byte(&mut self) {
        let drop_bits = self.bit_count % 8;
        self.bit_buf >>= drop_bits;
        self.bit_count -= drop_bits;
    }

    fn read_bytes_aligned(&mut self, out: &mut [u8]) -> bool {
        self.align_byte();
        for dst in out.iter_mut() {
            let Some(v) = self.read_bits(8) else {
                return false;
            };
            *dst = v as u8;
        }
        true
    }
}

struct HuffTable {
    max_bits: usize,
    counts: [u32; 16],
    symbols: Vec<u16>,
}

impl HuffTable {
    fn from_lengths(lengths: &[u8]) -> Option<Self> {
        let mut counts = [0u32; 16];
        let mut max_bits = 0usize;
        for &len in lengths {
            let l = len as usize;
            if l > 15 {
                return None;
            }
            if l > 0 {
                counts[l] += 1;
                if l > max_bits {
                    max_bits = l;
                }
            }
        }
        if max_bits == 0 {
            return Some(Self {
                max_bits: 0,
                counts,
                symbols: Vec::new(),
            });
        }
        let mut left = 1i32;
        for count in counts.iter().skip(1).take(15) {
            left <<= 1;
            left -= *count as i32;
            if left < 0 {
                return None;
            }
        }
        let mut offsets = [0usize; 16];
        let mut total = 0usize;
        for bits in 1..15 {
            offsets[bits + 1] = offsets[bits] + (counts[bits] as usize);
        }
        for count in counts.iter().skip(1) {
            total += *count as usize;
        }
        let mut symbols = vec![0u16; total];
        for (sym, &len) in lengths.iter().enumerate() {
            let l = len as usize;
            if l > 0 {
                let pos = offsets[l];
                symbols[pos] = u16::try_from(sym).ok()?;
                offsets[l] = pos + 1;
            }
        }
        Some(Self {
            max_bits,
            counts,
            symbols,
        })
    }

    fn decode(&self, reader: &mut BitReader<'_>) -> Option<u16> {
        if self.max_bits == 0 {
            return None;
        }
        let mut code = 0u32;
        let mut first = 0u32;
        let mut index = 0usize;
        for len in 1..=self.max_bits {
            let bit = reader.read_bits(1)?;
            code |= bit;
            let count = self.counts[len];
            if code < first + count {
                return self.symbols.get(index + ((code - first) as usize)).copied();
            }
            index += count as usize;
            first = (first + count) << 1;
            code <<= 1;
        }
        None
    }
}

fn fixed_huffman_tables() -> Option<(HuffTable, HuffTable)> {
    let mut lit_len = [0u8; 288];
    for item in lit_len.iter_mut().take(144) {
        *item = 8;
    }
    for item in lit_len.iter_mut().take(256).skip(144) {
        *item = 9;
    }
    for item in lit_len.iter_mut().take(280).skip(256) {
        *item = 7;
    }
    for item in lit_len.iter_mut().skip(280) {
        *item = 8;
    }
    let dist = [5u8; 32];
    Some((
        HuffTable::from_lengths(&lit_len)?,
        HuffTable::from_lengths(&dist)?,
    ))
}

fn read_dynamic_huffman_tables(reader: &mut BitReader<'_>) -> Option<(HuffTable, HuffTable)> {
    let hlit = (reader.read_bits(5)? as usize) + 257;
    let hdist = (reader.read_bits(5)? as usize) + 1;
    let hclen = (reader.read_bits(4)? as usize) + 4;
    if hlit > 286 || hdist > 30 {
        return None;
    }
    let mut cl_lengths = [0u8; 19];
    for &idx in CL_ORDER.iter().take(hclen) {
        cl_lengths[idx] = reader.read_bits(3)? as u8;
    }
    let cl_table = HuffTable::from_lengths(&cl_lengths)?;
    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let sym = cl_table.decode(reader)?;
        match sym {
            0..=15 => lengths.push(sym as u8),
            16 => {
                let prev = *lengths.last()?;
                let repeat = (reader.read_bits(2)? as usize) + 3;
                if lengths.len() + repeat > total {
                    return None;
                }
                lengths.resize(lengths.len() + repeat, prev);
            }
            17 => {
                let repeat = (reader.read_bits(3)? as usize) + 3;
                if lengths.len() + repeat > total {
                    return None;
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            18 => {
                let repeat = (reader.read_bits(7)? as usize) + 11;
                if lengths.len() + repeat > total {
                    return None;
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            _ => return None,
        }
    }
    let lit_table = HuffTable::from_lengths(&lengths[..hlit])?;
    let dist_table = HuffTable::from_lengths(&lengths[hlit..])?;
    Some((lit_table, dist_table))
}

fn inflate_huffman_block(
    reader: &mut BitReader<'_>,
    lit_table: &HuffTable,
    dist_table: &HuffTable,
    out: &mut Vec<u8>,
    max_output: usize,
) -> Option<()> {
    loop {
        let sym = lit_table.decode(reader)?;
        if sym < 256 {
            if out.len() >= max_output {
                return None;
            }
            out.push(sym as u8);
        } else if sym == 256 {
            return Some(());
        } else {
            let len_idx = (sym as usize).checked_sub(257)?;
            let len_base = usize::from(*LENGTH_BASE.get(len_idx)?);
            let len_extra = u32::from(*LENGTH_EXTRA.get(len_idx)?);
            let length = len_base + (reader.read_bits(len_extra)? as usize);

            let dist_sym = dist_table.decode(reader)? as usize;
            let dist_base = usize::from(*DIST_BASE.get(dist_sym)?);
            let dist_extra = u32::from(*DIST_EXTRA.get(dist_sym)?);
            let distance = dist_base + (reader.read_bits(dist_extra)? as usize);

            if distance == 0 || distance > out.len() {
                return None;
            }
            if out.len().checked_add(length)? > max_output {
                return None;
            }
            for _ in 0..length {
                let b = out[out.len() - distance];
                out.push(b);
            }
        }
    }
}

fn zlib_inflate(zlib: &[u8], max_output: usize) -> Option<Vec<u8>> {
    if zlib.len() < 6 {
        return None;
    }
    let cmf = u16::from(zlib[0]);
    let flg = u16::from(zlib[1]);
    if (cmf & 0x0F) != 8 || !(cmf * 256 + flg).is_multiple_of(31) {
        return None;
    }
    if (flg & 0x20) != 0 {
        return None;
    }
    let mut reader = BitReader::new(&zlib[2..zlib.len() - 4]);
    let mut out = Vec::with_capacity(max_output.min(1024 * 1024));
    loop {
        let bfinal = reader.read_bits(1)?;
        let btype = reader.read_bits(2)?;
        match btype {
            0 => {
                let mut hdr = [0u8; 4];
                if !reader.read_bytes_aligned(&mut hdr) {
                    return None;
                }
                let len = u16::from_le_bytes([hdr[0], hdr[1]]);
                let nlen = u16::from_le_bytes([hdr[2], hdr[3]]);
                if len != !nlen {
                    return None;
                }
                let len_usize = len as usize;
                if out.len().checked_add(len_usize)? > max_output {
                    return None;
                }
                let start = out.len();
                out.resize(start + len_usize, 0);
                if !reader.read_bytes_aligned(&mut out[start..]) {
                    return None;
                }
            }
            1 => {
                let (lit_table, dist_table) = fixed_huffman_tables()?;
                inflate_huffman_block(&mut reader, &lit_table, &dist_table, &mut out, max_output)?;
            }
            2 => {
                let (lit_table, dist_table) = read_dynamic_huffman_tables(&mut reader)?;
                inflate_huffman_block(&mut reader, &lit_table, &dist_table, &mut out, max_output)?;
            }
            _ => return None,
        }
        if bfinal == 1 {
            break;
        }
    }
    let tail = &zlib[zlib.len() - 4..];
    let expected_adler = u32::from_be_bytes([tail[0], tail[1], tail[2], tail[3]]);
    if adler32(&out) != expected_adler {
        return None;
    }
    Some(out)
}

fn paeth_predictor(a: u8, b: u8, c: u8) -> u8 {
    let ai = i32::from(a);
    let bi = i32::from(b);
    let ci = i32::from(c);
    let p = ai + bi - ci;
    let pa = (p - ai).abs();
    let pb = (p - bi).abs();
    let pc = (p - ci).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

fn unfilter_scanlines(raw: &[u8], width: usize, height: usize, bpp: usize) -> Option<Vec<u8>> {
    let row_bytes = width.checked_mul(bpp)?;
    let stride = row_bytes.checked_add(1)?;
    if raw.len() != height.checked_mul(stride)? {
        return None;
    }
    let mut out = vec![0u8; height.checked_mul(row_bytes)?];
    for y in 0..height {
        let src_start = y * stride;
        let filter = raw[src_start];
        let src = &raw[src_start + 1..src_start + stride];
        let dst_start = y * row_bytes;
        for x in 0..row_bytes {
            let cur = src[x];
            let left = if x >= bpp {
                out[dst_start + x - bpp]
            } else {
                0
            };
            let up = if y > 0 {
                out[dst_start - row_bytes + x]
            } else {
                0
            };
            let up_left = if y > 0 && x >= bpp {
                out[dst_start - row_bytes + x - bpp]
            } else {
                0
            };
            let val = match filter {
                0 => cur,
                1 => cur.wrapping_add(left),
                2 => cur.wrapping_add(up),
                3 => cur.wrapping_add(((u16::from(left) + u16::from(up)) / 2) as u8),
                4 => cur.wrapping_add(paeth_predictor(left, up, up_left)),
                _ => return None,
            };
            out[dst_start + x] = val;
        }
    }
    Some(out)
}

fn expand_to_rgba8(
    pixels: &[u8],
    width: usize,
    height: usize,
    color_type: u8,
    palette: &[u8],
    trns: &[u8],
) -> Option<Vec<u8>> {
    let count = width.checked_mul(height)?;
    let mut out = Vec::with_capacity(count.checked_mul(4)?);
    match color_type {
        0 => {
            if pixels.len() != count {
                return None;
            }
            for &g in pixels {
                out.extend_from_slice(&[g, g, g, 255]);
            }
        }
        2 => {
            if pixels.len() != count.checked_mul(3)? {
                return None;
            }
            for rgb in pixels.chunks_exact(3) {
                out.extend_from_slice(&[rgb[0], rgb[1], rgb[2], 255]);
            }
        }
        3 => {
            if pixels.len() != count || !palette.len().is_multiple_of(3) {
                return None;
            }
            let entry_count = palette.len() / 3;
            for &idx in pixels {
                let i = idx as usize;
                if i >= entry_count {
                    return None;
                }
                let a = trns.get(i).copied().unwrap_or(255);
                out.extend_from_slice(&[palette[i * 3], palette[i * 3 + 1], palette[i * 3 + 2], a]);
            }
        }
        4 => {
            if pixels.len() != count.checked_mul(2)? {
                return None;
            }
            for ga in pixels.chunks_exact(2) {
                out.extend_from_slice(&[ga[0], ga[0], ga[0], ga[1]]);
            }
        }
        6 => {
            if pixels.len() != count.checked_mul(4)? {
                return None;
            }
            out.extend_from_slice(pixels);
        }
        _ => return None,
    }
    Some(out)
}

/// Decodes a non-interlaced 8-bit PNG into straight-alpha RGBA8 pixels.
pub fn decode_png_rgba8(bytes: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    if bytes.len() < 8 || bytes[..8] != PNG_SIGNATURE {
        return None;
    }
    let mut pos = 8usize;
    let mut width = 0u32;
    let mut height = 0u32;
    let mut color_type = 0u8;
    let mut saw_ihdr = false;
    let mut saw_iend = false;
    let mut palette = Vec::new();
    let mut trns = Vec::new();
    let mut idat = Vec::new();

    while pos < bytes.len() {
        let len_bytes: [u8; 4] = bytes.get(pos..pos + 4)?.try_into().ok()?;
        let len = u32::from_be_bytes(len_bytes) as usize;
        let type_bytes: [u8; 4] = bytes.get(pos + 4..pos + 8)?.try_into().ok()?;
        let data_start = pos.checked_add(8)?;
        let data_end = data_start.checked_add(len)?;
        let data = bytes.get(data_start..data_end)?;
        let crc_end = data_end.checked_add(4)?;
        let crc_bytes: [u8; 4] = bytes.get(data_end..crc_end)?.try_into().ok()?;
        let stored_crc = u32::from_be_bytes(crc_bytes);
        let computed_crc = crc32_bytes(&bytes[pos + 4..data_end]);
        if stored_crc != computed_crc {
            return None;
        }
        pos = crc_end;

        match &type_bytes {
            b"IHDR" => {
                if saw_ihdr || data.len() != 13 {
                    return None;
                }
                width = u32::from_be_bytes([data[0], data[1], data[2], data[3]]);
                height = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
                let bit_depth = data[8];
                color_type = data[9];
                let compression = data[10];
                let filter = data[11];
                let interlace = data[12];
                if !valid_dim_u32(width)
                    || !valid_dim_u32(height)
                    || !within_pixel_budget(width, height)
                    || bit_depth != 8
                    || compression != 0
                    || filter != 0
                    || interlace != 0
                {
                    return None;
                }
                saw_ihdr = true;
            }
            b"PLTE" => {
                palette.extend_from_slice(data);
            }
            b"tRNS" => {
                trns.extend_from_slice(data);
            }
            b"IDAT" => {
                idat.extend_from_slice(data);
            }
            b"IEND" => {
                saw_iend = true;
                break;
            }
            _ => {}
        }
    }

    if !saw_ihdr || !saw_iend || idat.is_empty() {
        return None;
    }
    let bpp = match color_type {
        0 | 3 => 1usize,
        2 => 3usize,
        4 => 2usize,
        6 => 4usize,
        _ => return None,
    };
    let w = width as usize;
    let h = height as usize;
    let expected_raw = h.checked_mul(w.checked_mul(bpp)?.checked_add(1)?)?;
    let raw = zlib_inflate(&idat, expected_raw)?;
    let unfiltered = unfilter_scanlines(&raw, w, h, bpp)?;
    let rgba = expand_to_rgba8(&unfiltered, w, h, color_type, &palette, &trns)?;
    Some((width, height, rgba))
}

/* ---- C-ABI Exports ---- */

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
        src_rgba.push(((bits >> 24) & 0xFF) as u8);
        src_rgba.push(((bits >> 16) & 0xFF) as u8);
        src_rgba.push(((bits >> 8) & 0xFF) as u8);
        src_rgba.push((bits & 0xFF) as u8);
    }
    let Some(resized) = resize_rgba_premultiplied(sw, sh, &src_rgba, dw, dh) else {
        return ERR_INVALID;
    };
    insert_rgba_canvas(dw, dh, resized).unwrap_or(ERR_INVALID)
}

/// Decode `src_path` (8-bit non-interlaced PNG), resize to `dst_w` x `dst_h` with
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
    let Some((sw, sh, src_rgba)) = decode_png_rgba8(&input_bytes) else {
        return ERR_INVALID;
    };
    let Some(resized) = resize_rgba_premultiplied(sw, sh, &src_rgba, dw, dh) else {
        return ERR_INVALID;
    };
    let Some(frame) = RgbaFrame::try_new(dw, dh, &resized) else {
        return ERR_INVALID;
    };
    let Some(png) = encode_rgba8(&frame) else {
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
            let Some((w, hh, decoded)) = decode_png_rgba8(&disk) else {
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
    fn png_decoder_handles_filters_and_deflate_blocks() {
        // Construct a 2x2 RGBA8 PNG exercising filter types 1 (Sub), 2 (Up), 3 (Avg), 4 (Paeth).
        let width = 2usize;
        let height = 2usize;
        let bpp = 4usize;
        let expected: [u8; 16] = [
            10, 20, 30, 255, 40, 50, 60, 200, // row 0
            70, 80, 90, 150, 100, 110, 120, 255, // row 1
        ];
        // Filter 1 (Sub) on row 0, Filter 4 (Paeth) on row 1.
        let mut raw = Vec::new();
        raw.push(1u8);
        raw.extend_from_slice(&expected[0..4]);
        for x in 4..8 {
            raw.push(expected[x].wrapping_sub(expected[x - 4]));
        }
        raw.push(4u8);
        for x in 0..8 {
            let left = if x >= bpp { expected[8 + x - bpp] } else { 0 };
            let up = expected[x];
            let up_left = if x >= bpp { expected[x - bpp] } else { 0 };
            raw.push(expected[8 + x].wrapping_sub(paeth_predictor(left, up, up_left)));
        }
        let Some(unfiltered) = unfilter_scanlines(&raw, width, height, bpp) else {
            panic!("unfilter failed");
        };
        assert_eq!(unfiltered.as_slice(), &expected);

        // Fixed-Huffman deflate block encoding "Hello" (RFC 1951 Section 3.2.6).
        let mut bits = Vec::<u8>::new();
        let mut push_bits = |val: u32, n: u32, acc: &mut (u64, u32)| {
            acc.0 |= u64::from(val) << acc.1;
            acc.1 += n;
            while acc.1 >= 8 {
                bits.push((acc.0 & 0xFF) as u8);
                acc.0 >>= 8;
                acc.1 -= 8;
            }
        };
        let mut acc = (0u64, 0u32);
        push_bits(1, 1, &mut acc); // BFINAL = 1
        push_bits(1, 2, &mut acc); // BTYPE = 01 (fixed Huffman)
        for &b in b"Hello" {
            // Fixed Huffman codes for 0..=143 are 8-bit MSB-first starting at 0x30.
            let code = (0x30u32 + u32::from(b)).reverse_bits() >> 24;
            push_bits(code, 8, &mut acc);
        }
        // End-of-block symbol 256 is 7-bit 0b0000000.
        push_bits(0, 7, &mut acc);
        if acc.1 > 0 {
            bits.push((acc.0 & 0xFF) as u8);
        }
        let mut zlib = vec![0x78, 0x9C];
        zlib.extend_from_slice(&bits);
        zlib.extend_from_slice(&adler32(b"Hello").to_be_bytes());
        let Some(decoded) = zlib_inflate(&zlib, 64) else {
            panic!("fixed Huffman inflate failed");
        };
        assert_eq!(decoded.as_slice(), b"Hello");
    }

    #[test]
    fn dynamic_huffman_obeys_output_limit_and_adler() {
        // zlib.compress(b"abcdef" * 2048), dynamic Huffman with overlapping copies.
        let mut stream = [
            120, 156, 237, 196, 55, 1, 0, 0, 8, 0, 160, 172, 206, 254, 17, 172, 225, 1, 7, 145,
            213, 179, 97, 219, 182, 109, 219, 182, 109, 219, 182, 109, 219, 182, 109, 219, 182,
            109, 219, 182, 31, 127, 54, 77, 169, 15,
        ];
        let expected = b"abcdef".repeat(2048);
        assert_eq!(
            zlib_inflate(&stream, expected.len()).as_deref(),
            Some(expected.as_slice())
        );
        assert!(zlib_inflate(&stream, expected.len() - 1).is_none());
        let last = stream.len() - 1;
        stream[last] ^= 1;
        assert!(zlib_inflate(&stream, expected.len()).is_none());
        for length in 0..stream.len() {
            assert!(zlib_inflate(&stream[..length], expected.len()).is_none());
        }
    }

    #[test]
    fn grayscale_rgb_palette_and_filter_boundaries() {
        for (kind, bytes, pixel) in [
            (0, &[7][..], [7, 7, 7, 255]),
            (2, &[7, 8, 9][..], [7, 8, 9, 255]),
            (3, &[0][..], [7, 8, 9, 42]),
            (4, &[7, 42][..], [7, 7, 7, 42]),
            (6, &[7, 8, 9, 42][..], [7, 8, 9, 42]),
        ] {
            assert_eq!(
                expand_to_rgba8(bytes, 1, 1, kind, &[7, 8, 9], &[42]).as_deref(),
                Some(&pixel[..])
            );
            assert!(expand_to_rgba8(bytes, 2, 1, kind, &[], &[]).is_none());
        }
        assert!(expand_to_rgba8(&[1], 1, 1, 3, &[7, 8, 9], &[]).is_none());
        assert!(expand_to_rgba8(&[0], 1, 1, 1, &[], &[]).is_none());
        assert_eq!(
            unfilter_scanlines(&[2, 2, 4, 3, 5, 6], 2, 2, 1),
            Some(vec![2, 4, 6, 11])
        );
        assert!(unfilter_scanlines(&[5, 0], 1, 1, 1).is_none());
        assert!(decode_png_rgba8(&[]).is_none());
        let frame = RgbaFrame::try_new(1, 1, &[1, 2, 3, 4]).expect("pixel");
        let mut png = encode_rgba8(&frame).expect("PNG");
        for length in 0..png.len() {
            assert!(decode_png_rgba8(&png[..length]).is_none());
        }
        png[16] ^= 1;
        assert!(decode_png_rgba8(&png).is_none());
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
}
