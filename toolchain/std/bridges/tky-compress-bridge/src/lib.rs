use std::io::{self, ErrorKind, Read, Write};

use flate2::bufread::GzDecoder;
use flate2::read::DeflateDecoder;
use flate2::write::{DeflateEncoder, GzEncoder, ZlibEncoder};
use flate2::{Compression, Crc, Decompress, FlushDecompress, Status};

pub const OP_GZIP_COMPRESS: i64 = 1;
pub const OP_GZIP_DECOMPRESS: i64 = 2;
pub const OP_DEFLATE_COMPRESS: i64 = 3;
pub const OP_DEFLATE_DECOMPRESS: i64 = 4;
pub const OP_DEFLATE_RAW_COMPRESS: i64 = 5;
pub const OP_DEFLATE_RAW_DECOMPRESS: i64 = 6;
pub const OP_ZSTD_COMPRESS: i64 = 7;
pub const OP_ZSTD_DECOMPRESS: i64 = 8;
pub const OP_BROTLI_COMPRESS: i64 = 9;
pub const OP_BROTLI_DECOMPRESS: i64 = 10;

const READ_CHUNK_SIZE: usize = 16 * 1024;
const BROTLI_BUF_SIZE: usize = 4096;
const BROTLI_QUALITY: u32 = 6;
const BROTLI_LGWIN: u32 = 22;
const ZSTD_LEVEL: i32 = 3;
const ZSTD_MIN_WINDOW_LOG: u32 = 10;
const ZSTD_MAX_WINDOW_LOG: u32 = 26;

fn zstd_window_log_max(max_bytes: usize) -> u32 {
    let min_win = 1usize << ZSTD_MIN_WINDOW_LOG;
    let max_win = 1usize << ZSTD_MAX_WINDOW_LOG;
    let capped = max_bytes.clamp(min_win, max_win);
    capped
        .next_power_of_two()
        .trailing_zeros()
        .clamp(ZSTD_MIN_WINDOW_LOG, ZSTD_MAX_WINDOW_LOG)
}

#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompressStatus {
    Ok = 0,
    UnexpectedEof = 1,
    InvalidMagic = 2,
    InvalidHeader = 3,
    ChecksumMismatch = 4,
    LengthMismatch = 5,
    LimitExceeded = 6,
    UnsupportedAlgorithm = 7,
    CorruptStream = 8,
    BackendFailure = 9,
    InvalidLevel = 10,
}

#[derive(Debug)]
pub enum ReadBoundedError {
    LimitExceeded,
    Io(io::Error),
}

/// Stream-read from `reader` without exceeding `limit` output bytes.
///
/// Wraps `reader.take((limit as u64).saturating_add(1))` and reads into a
/// fixed 16 KiB buffer so decompression bombs fail immediately before
/// allocating unbounded memory.
pub fn read_bounded<R: Read>(reader: R, limit: usize) -> Result<Vec<u8>, ReadBoundedError> {
    let mut out = Vec::new();
    read_bounded_into(reader, limit, &mut out)?;
    Ok(out)
}

fn read_bounded_into<R: Read>(
    reader: R,
    limit: usize,
    out: &mut Vec<u8>,
) -> Result<(), ReadBoundedError> {
    let cap = (limit as u64).saturating_add(1);
    let mut limited = reader.take(cap);
    let mut chunk = vec![0u8; READ_CHUNK_SIZE];
    loop {
        match limited.read(&mut chunk) {
            Ok(0) => return Ok(()),
            Ok(n) => {
                let next_len = match out.len().checked_add(n) {
                    Some(v) => v,
                    None => return Err(ReadBoundedError::LimitExceeded),
                };
                if next_len > limit {
                    return Err(ReadBoundedError::LimitExceeded);
                }
                out.extend_from_slice(&chunk[..n]);
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(ReadBoundedError::Io(e)),
        }
    }
}

fn parse_limit(limit: i64) -> Result<usize, CompressStatus> {
    if limit < 0 {
        return Err(CompressStatus::LimitExceeded);
    }
    Ok(usize::try_from(limit).unwrap_or(usize::MAX))
}

fn classify_gzip_io_error(err: &io::Error) -> CompressStatus {
    let msg = err.to_string().to_ascii_lowercase();
    if msg.contains("checksum") || msg.contains("data check") || msg.contains("crc") {
        CompressStatus::ChecksumMismatch
    } else if msg.contains("length") || msg.contains("isize") {
        CompressStatus::LengthMismatch
    } else if msg.contains("header") || msg.contains("method") {
        CompressStatus::InvalidHeader
    } else if err.kind() == ErrorKind::UnexpectedEof
        || msg.contains("unexpected eof")
        || msg.contains("end of file")
        || msg.contains("truncated")
    {
        CompressStatus::UnexpectedEof
    } else {
        CompressStatus::CorruptStream
    }
}

fn classify_deflate_raw_io_error(err: &io::Error) -> CompressStatus {
    let msg = err.to_string().to_ascii_lowercase();
    if err.kind() == ErrorKind::UnexpectedEof
        || msg.contains("unexpected eof")
        || msg.contains("end of file")
        || msg.contains("truncated")
    {
        CompressStatus::UnexpectedEof
    } else {
        CompressStatus::CorruptStream
    }
}

fn classify_zstd_io_error(err: &io::Error) -> CompressStatus {
    let msg = err.to_string().to_ascii_lowercase();
    if msg.contains("window")
        || msg.contains("too much memory")
        || msg.contains("memory allocation")
    {
        CompressStatus::LimitExceeded
    } else if msg.contains("checksum") || msg.contains("data corruption") {
        CompressStatus::ChecksumMismatch
    } else if msg.contains("content size") || msg.contains("length") {
        CompressStatus::LengthMismatch
    } else if msg.contains("unknown frame") || msg.contains("magic") {
        CompressStatus::InvalidMagic
    } else if err.kind() == ErrorKind::UnexpectedEof
        || msg.contains("incomplete")
        || msg.contains("truncated")
        || msg.contains("unexpected eof")
        || msg.contains("end of file")
    {
        CompressStatus::UnexpectedEof
    } else {
        CompressStatus::CorruptStream
    }
}

fn classify_brotli_io_error(err: &io::Error) -> CompressStatus {
    let msg = err.to_string().to_ascii_lowercase();
    if err.kind() == ErrorKind::UnexpectedEof
        || msg.contains("eof")
        || msg.contains("truncated")
        || msg.contains("incomplete")
        || msg.contains("needs more input")
    {
        CompressStatus::UnexpectedEof
    } else {
        CompressStatus::CorruptStream
    }
}

fn is_zstd_magic(input: &[u8]) -> bool {
    if input.len() < 4 {
        return false;
    }
    if input[..4] == [0x28, 0xb5, 0x2f, 0xfd] {
        return true;
    }
    (0x50..=0x5f).contains(&input[0]) && input[1..4] == [0x2a, 0x4d, 0x18]
}

fn parse_compress_level(op: i64, param: i64) -> Result<Option<i32>, CompressStatus> {
    if param < 0 {
        return Err(CompressStatus::InvalidLevel);
    }
    if param == 0 {
        return Ok(None);
    }
    let level = i32::try_from(param - 1).map_err(|_| CompressStatus::InvalidLevel)?;
    let valid = match op {
        OP_GZIP_COMPRESS | OP_DEFLATE_COMPRESS | OP_DEFLATE_RAW_COMPRESS => {
            (1..=9).contains(&level)
        }
        OP_BROTLI_COMPRESS => (0..=11).contains(&level),
        OP_ZSTD_COMPRESS => (1..=22).contains(&level),
        _ => return Err(CompressStatus::UnsupportedAlgorithm),
    };
    if !valid {
        return Err(CompressStatus::InvalidLevel);
    }
    Ok(Some(level))
}

fn gzip_compress(input: &[u8], level: Option<i32>) -> Result<Vec<u8>, CompressStatus> {
    let comp = match level {
        Some(l) => Compression::new(l as u32),
        None => Compression::default(),
    };
    let mut enc = GzEncoder::new(Vec::new(), comp);
    enc.write_all(input)
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.finish().map_err(|_| CompressStatus::BackendFailure)
}

fn classify_gzip_trailer_mismatch(input: &[u8], out: &[u8]) -> CompressStatus {
    if input.len() >= 18 {
        let n = input.len();
        let expected_crc =
            u32::from_le_bytes([input[n - 8], input[n - 7], input[n - 6], input[n - 5]]);
        let expected_len =
            u32::from_le_bytes([input[n - 4], input[n - 3], input[n - 2], input[n - 1]]);
        let mut crc = Crc::new();
        crc.update(out);
        if crc.sum() != expected_crc {
            return CompressStatus::ChecksumMismatch;
        }
        if crc.amount() != expected_len {
            return CompressStatus::LengthMismatch;
        }
    }
    CompressStatus::ChecksumMismatch
}

fn gzip_decompress(input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    let max_bytes = parse_limit(limit)?;
    if input.len() >= 2 && (input[0] != 0x1f || input[1] != 0x8b) {
        return Err(CompressStatus::InvalidMagic);
    }
    if input.len() < 18 {
        return Err(CompressStatus::UnexpectedEof);
    }
    if input[2] != 8 {
        return Err(CompressStatus::InvalidHeader);
    }
    let mut dec = GzDecoder::new(io::Cursor::new(input));
    let mut out = Vec::new();
    match read_bounded_into(&mut dec, max_bytes, &mut out) {
        Ok(()) => {}
        Err(ReadBoundedError::LimitExceeded) => return Err(CompressStatus::LimitExceeded),
        Err(ReadBoundedError::Io(e)) => {
            let msg = e.to_string().to_ascii_lowercase();
            if msg.contains("matching checksum") {
                return Err(classify_gzip_trailer_mismatch(input, &out));
            }
            return Err(classify_gzip_io_error(&e));
        }
    }
    if dec.into_inner().position() as usize != input.len() {
        return Err(CompressStatus::CorruptStream);
    }
    Ok(out)
}

fn zlib_compress(input: &[u8], level: Option<i32>) -> Result<Vec<u8>, CompressStatus> {
    let comp = match level {
        Some(l) => Compression::new(l as u32),
        None => Compression::default(),
    };
    let mut enc = ZlibEncoder::new(Vec::new(), comp);
    enc.write_all(input)
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.finish().map_err(|_| CompressStatus::BackendFailure)
}

fn zlib_decompress(input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    let max_bytes = parse_limit(limit)?;
    if input.len() < 6 {
        return Err(CompressStatus::UnexpectedEof);
    }
    let cmf = input[0];
    let flg = input[1];
    if (cmf & 0x0f) != 8
        || (cmf >> 4) > 7
        || ((u16::from(cmf) * 256 + u16::from(flg)) % 31) != 0
        || (flg & 0x20) != 0
    {
        return Err(CompressStatus::InvalidHeader);
    }
    let mut dec = Decompress::new(true);
    let mut chunk = vec![0u8; READ_CHUNK_SIZE];
    let mut out = Vec::new();
    loop {
        let in_before = dec.total_in();
        let out_before = dec.total_out();
        let in_pos = in_before as usize;
        let status = match dec.decompress(&input[in_pos..], &mut chunk, FlushDecompress::None) {
            Ok(s) => s,
            Err(e) => {
                let msg = e.message().unwrap_or("").to_ascii_lowercase();
                if msg.contains("data check") || msg.contains("checksum") || msg.contains("adler") {
                    return Err(CompressStatus::ChecksumMismatch);
                }
                return Err(CompressStatus::CorruptStream);
            }
        };
        let produced = (dec.total_out() - out_before) as usize;
        let consumed = (dec.total_in() - in_before) as usize;
        if produced > 0 {
            let next_len = match out.len().checked_add(produced) {
                Some(v) => v,
                None => return Err(CompressStatus::LimitExceeded),
            };
            if next_len > max_bytes {
                return Err(CompressStatus::LimitExceeded);
            }
            out.extend_from_slice(&chunk[..produced]);
        }
        match status {
            Status::StreamEnd => break,
            Status::Ok | Status::BufError => {
                if produced == 0 && consumed == 0 {
                    return Err(CompressStatus::UnexpectedEof);
                }
            }
        }
    }
    if dec.total_in() as usize != input.len() {
        return Err(CompressStatus::CorruptStream);
    }
    Ok(out)
}

fn deflate_raw_compress(input: &[u8], level: Option<i32>) -> Result<Vec<u8>, CompressStatus> {
    let comp = match level {
        Some(l) => Compression::new(l as u32),
        None => Compression::default(),
    };
    let mut enc = DeflateEncoder::new(Vec::new(), comp);
    enc.write_all(input)
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.finish().map_err(|_| CompressStatus::BackendFailure)
}

fn deflate_raw_decompress(input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    let max_bytes = parse_limit(limit)?;
    if input.is_empty() {
        return Err(CompressStatus::UnexpectedEof);
    }
    let mut dec = DeflateDecoder::new(input);
    let out = match read_bounded(&mut dec, max_bytes) {
        Ok(v) => v,
        Err(ReadBoundedError::LimitExceeded) => return Err(CompressStatus::LimitExceeded),
        Err(ReadBoundedError::Io(e)) => return Err(classify_deflate_raw_io_error(&e)),
    };
    if dec.total_in() as usize != input.len() {
        return Err(CompressStatus::CorruptStream);
    }
    Ok(out)
}

fn zstd_compress(input: &[u8], level: Option<i32>) -> Result<Vec<u8>, CompressStatus> {
    let mut enc = zstd::stream::write::Encoder::new(Vec::new(), level.unwrap_or(ZSTD_LEVEL))
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.include_checksum(true)
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.set_pledged_src_size(Some(input.len() as u64))
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.write_all(input)
        .map_err(|_| CompressStatus::BackendFailure)?;
    enc.finish().map_err(|_| CompressStatus::BackendFailure)
}

fn zstd_decompress(input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    let max_bytes = parse_limit(limit)?;
    if input.len() < 4 {
        return Err(CompressStatus::UnexpectedEof);
    }
    if !is_zstd_magic(input) {
        return Err(CompressStatus::InvalidMagic);
    }
    let mut dec =
        zstd::stream::read::Decoder::new(input).map_err(|e| classify_zstd_io_error(&e))?;
    dec.window_log_max(zstd_window_log_max(max_bytes))
        .map_err(|e| classify_zstd_io_error(&e))?;
    let out = match read_bounded(&mut dec, max_bytes) {
        Ok(v) => v,
        Err(ReadBoundedError::LimitExceeded) => return Err(CompressStatus::LimitExceeded),
        Err(ReadBoundedError::Io(e)) => return Err(classify_zstd_io_error(&e)),
    };
    Ok(out)
}

fn brotli_compress(input: &[u8], level: Option<i32>) -> Result<Vec<u8>, CompressStatus> {
    let quality = level.map_or(BROTLI_QUALITY, |l| l as u32);
    let mut out = Vec::new();
    {
        let mut enc =
            brotli::CompressorWriter::new(&mut out, BROTLI_BUF_SIZE, quality, BROTLI_LGWIN);
        enc.write_all(input)
            .map_err(|_| CompressStatus::BackendFailure)?;
        enc.flush().map_err(|_| CompressStatus::BackendFailure)?;
    }
    Ok(out)
}

fn brotli_decompress(input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    let max_bytes = parse_limit(limit)?;
    if input.is_empty() {
        return Err(CompressStatus::UnexpectedEof);
    }
    let mut dec = brotli::Decompressor::new(input, BROTLI_BUF_SIZE);
    let out = match read_bounded(&mut dec, max_bytes) {
        Ok(v) => v,
        Err(ReadBoundedError::LimitExceeded) => return Err(CompressStatus::LimitExceeded),
        Err(ReadBoundedError::Io(e)) => return Err(classify_brotli_io_error(&e)),
    };
    let mut trailing_probe = [0u8; 1];
    match dec.read(&mut trailing_probe) {
        Ok(0) => {}
        Ok(_) => return Err(CompressStatus::LimitExceeded),
        Err(_) => return Err(CompressStatus::CorruptStream),
    }
    if !dec.into_inner().is_empty() {
        return Err(CompressStatus::CorruptStream);
    }
    Ok(out)
}

#[cfg(feature = "c-abi")]
unsafe fn run_c_abi<F>(
    input: *const u8,
    input_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
    f: F,
) -> i32
where
    F: FnOnce(&[u8]) -> Result<Vec<u8>, CompressStatus>,
{
    if out_ptr.is_null() || out_len.is_null() {
        return CompressStatus::BackendFailure as i32;
    }
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    if input_len > 0 && input.is_null() {
        return CompressStatus::BackendFailure as i32;
    }
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let slice = if input_len == 0 {
            &[]
        } else {
            // SAFETY: caller guarantees `input` is valid for `input_len` readable bytes.
            unsafe { std::slice::from_raw_parts(input, input_len) }
        };
        match f(slice) {
            Ok(bytes) => {
                if !bytes.is_empty() {
                    let mut boxed = bytes.into_boxed_slice();
                    let len = boxed.len();
                    let ptr = boxed.as_mut_ptr();
                    std::mem::forget(boxed);
                    unsafe {
                        *out_ptr = ptr;
                        *out_len = len;
                    }
                }
                CompressStatus::Ok as i32
            }
            Err(status) => status as i32,
        }
    }))
    .unwrap_or(CompressStatus::BackendFailure as i32)
}

fn dispatch_flate(op: i64, input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    match op {
        OP_GZIP_COMPRESS => gzip_compress(input, parse_compress_level(op, limit)?),
        OP_GZIP_DECOMPRESS => gzip_decompress(input, limit),
        OP_DEFLATE_COMPRESS => zlib_compress(input, parse_compress_level(op, limit)?),
        OP_DEFLATE_DECOMPRESS => zlib_decompress(input, limit),
        OP_DEFLATE_RAW_COMPRESS => deflate_raw_compress(input, parse_compress_level(op, limit)?),
        OP_DEFLATE_RAW_DECOMPRESS => deflate_raw_decompress(input, limit),
        _ => Err(CompressStatus::UnsupportedAlgorithm),
    }
}

fn dispatch_zstd(op: i64, input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    match op {
        OP_ZSTD_COMPRESS => zstd_compress(input, parse_compress_level(op, limit)?),
        OP_ZSTD_DECOMPRESS => zstd_decompress(input, limit),
        _ => Err(CompressStatus::UnsupportedAlgorithm),
    }
}

fn dispatch_brotli(op: i64, input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    match op {
        OP_BROTLI_COMPRESS => brotli_compress(input, parse_compress_level(op, limit)?),
        OP_BROTLI_DECOMPRESS => brotli_decompress(input, limit),
        _ => Err(CompressStatus::UnsupportedAlgorithm),
    }
}

/// Shared by native C-ABI and Wasmtime hosts.
pub fn dispatch(op: i64, input: &[u8], limit: i64) -> Result<Vec<u8>, CompressStatus> {
    match op {
        OP_GZIP_COMPRESS..=OP_DEFLATE_RAW_DECOMPRESS => dispatch_flate(op, input, limit),
        OP_ZSTD_COMPRESS..=OP_ZSTD_DECOMPRESS => dispatch_zstd(op, input, limit),
        OP_BROTLI_COMPRESS..=OP_BROTLI_DECOMPRESS => dispatch_brotli(op, input, limit),
        _ => Err(CompressStatus::UnsupportedAlgorithm),
    }
}

/// # Safety
/// `out_ptr` and `out_len` must be valid, writable, non-aliasing pointers.
/// When `input_len > 0`, `input` must point to `input_len` readable bytes.
/// Any non-null `*out_ptr` returned on status `0` must be freed via `tky_compress_free`.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_compress_flate_raw(
    op: i64,
    input: *const u8,
    input_len: usize,
    limit: i64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    unsafe { run_c_abi(input, input_len, out_ptr, out_len, |s| dispatch_flate(op, s, limit)) }
}

/// # Safety
/// Same contract as `tky_compress_flate_raw`; accepts only Zstd ops (7..=8).
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_compress_zstd_raw(
    op: i64,
    input: *const u8,
    input_len: usize,
    limit: i64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    unsafe { run_c_abi(input, input_len, out_ptr, out_len, |s| dispatch_zstd(op, s, limit)) }
}

/// # Safety
/// Same contract as `tky_compress_flate_raw`; accepts only Brotli ops (9..=10).
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_compress_brotli_raw(
    op: i64,
    input: *const u8,
    input_len: usize,
    limit: i64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    unsafe { run_c_abi(input, input_len, out_ptr, out_len, |s| dispatch_brotli(op, s, limit)) }
}

/// # Safety
/// `out_ptr` and `out_len` must be valid, writable, non-aliasing pointers.
/// When `input_len > 0`, `input` must point to `input_len` readable bytes.
/// Any non-null `*out_ptr` returned on status `0` must be freed via `tky_compress_free`.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_compress_dispatch_raw(
    op: i64,
    input: *const u8,
    input_len: usize,
    limit: i64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    match op {
        OP_GZIP_COMPRESS..=OP_DEFLATE_RAW_DECOMPRESS => unsafe {
            tky_compress_flate_raw(op, input, input_len, limit, out_ptr, out_len)
        },
        OP_ZSTD_COMPRESS..=OP_ZSTD_DECOMPRESS => unsafe {
            tky_compress_zstd_raw(op, input, input_len, limit, out_ptr, out_len)
        },
        OP_BROTLI_COMPRESS..=OP_BROTLI_DECOMPRESS => unsafe {
            tky_compress_brotli_raw(op, input, input_len, limit, out_ptr, out_len)
        },
        _ => unsafe {
            run_c_abi(input, input_len, out_ptr, out_len, |_| {
                Err(CompressStatus::UnsupportedAlgorithm)
            })
        },
    }
}

/// # Safety
/// `ptr` must be null (or `len == 0`) or a buffer previously allocated by
/// `tky_compress_dispatch_raw` with the exact returned `len`, and not yet freed.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_compress_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL_OPS: &[(i64, i64, &str)] = &[
        (OP_GZIP_COMPRESS, OP_GZIP_DECOMPRESS, "gzip"),
        (OP_DEFLATE_COMPRESS, OP_DEFLATE_DECOMPRESS, "deflate"),
        (
            OP_DEFLATE_RAW_COMPRESS,
            OP_DEFLATE_RAW_DECOMPRESS,
            "deflate-raw",
        ),
        (OP_ZSTD_COMPRESS, OP_ZSTD_DECOMPRESS, "zstd"),
        (OP_BROTLI_COMPRESS, OP_BROTLI_DECOMPRESS, "brotli"),
    ];

    fn large_payload() -> Vec<u8> {
        let unit = b"line=tsukuyomi alpha beta gamma delta epsilon zeta 0123456789\n";
        let mut out = Vec::with_capacity(150_000);
        while out.len() < 145_000 {
            out.extend_from_slice(unit);
        }
        out
    }

    #[test]
    fn roundtrip_all_codecs_and_payload_shapes() {
        let binary: Vec<u8> = (0..=255u8)
            .flat_map(|b| [b, 0u8, 255u8, b.wrapping_mul(37)])
            .collect();
        let big = large_payload();
        let payloads: &[&[u8]] = &[
            b"",
            b"a",
            b"hello world! hello world! hello world! 0123456789abcdef",
            &binary,
            &big,
        ];
        for &(enc, dec, name) in ALL_OPS {
            for payload in payloads {
                let comp = dispatch(enc, payload, 0).expect("compress succeeds");
                let out = dispatch(dec, &comp, 67_108_864)
                    .unwrap_or_else(|e| panic!("{name} decompress failed: {e:?}"));
                assert_eq!(&out, payload, "{name} roundtrip mismatch");
            }
        }
    }

    #[test]
    fn decompression_bomb_and_limit_boundaries() {
        let bomb = vec![b'A'; 1_048_576];
        let small = b"exact-boundary-payload";
        let one = b"x";
        for &(enc, dec, name) in ALL_OPS {
            let comp_bomb = dispatch(enc, &bomb, 0).expect("compress bomb");
            assert!(comp_bomb.len() < bomb.len(), "{name} should compress bomb");
            assert_eq!(
                dispatch(dec, &comp_bomb, 512),
                Err(CompressStatus::LimitExceeded),
                "{name} bomb must fail at 512"
            );

            let comp_small = dispatch(enc, small, 0).expect("compress small");
            assert_eq!(
                dispatch(dec, &comp_small, small.len() as i64).expect("exact limit"),
                small,
                "{name} exact limit must succeed"
            );
            assert_eq!(
                dispatch(dec, &comp_small, (small.len() - 1) as i64),
                Err(CompressStatus::LimitExceeded),
                "{name} len-1 limit must fail"
            );
            assert_eq!(
                dispatch(dec, &comp_small, -1),
                Err(CompressStatus::LimitExceeded),
                "{name} negative limit must fail"
            );

            let comp_empty = dispatch(enc, b"", 0).expect("compress empty");
            assert_eq!(
                dispatch(dec, &comp_empty, 0).expect("limit 0 empty"),
                Vec::<u8>::new(),
                "{name} empty with limit 0 must succeed"
            );
            let comp_one = dispatch(enc, one, 0).expect("compress one");
            assert_eq!(
                dispatch(dec, &comp_one, 0),
                Err(CompressStatus::LimitExceeded),
                "{name} 1-byte with limit 0 must fail"
            );
        }
    }

    #[test]
    fn gzip_error_classification_and_trailing_bytes() {
        let payload = b"fsl-replay-payload-tsukuyomi-tsukuyomi";
        let gz = dispatch(OP_GZIP_COMPRESS, payload, 0).expect("gzip compress");

        let mut bad_magic = gz.clone();
        bad_magic[0] = 0;
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &bad_magic, 1024),
            Err(CompressStatus::InvalidMagic)
        );

        let mut bad_method = gz.clone();
        bad_method[2] = 9;
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &bad_method, 1024),
            Err(CompressStatus::InvalidHeader)
        );

        let mut bad_blk = gz.clone();
        bad_blk[10] = 7;
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &bad_blk, 1024),
            Err(CompressStatus::CorruptStream)
        );

        let mut bad_crc = gz.clone();
        let crc_idx = bad_crc.len() - 5;
        bad_crc[crc_idx] ^= 1;
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &bad_crc, 1024),
            Err(CompressStatus::ChecksumMismatch)
        );

        let mut bad_len = gz.clone();
        let len_idx = bad_len.len() - 1;
        bad_len[len_idx] ^= 1;
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &bad_len, 1024),
            Err(CompressStatus::LengthMismatch)
        );

        let trunc = &gz[..gz.len() - 3];
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, trunc, 1024),
            Err(CompressStatus::UnexpectedEof)
        );

        let mut trailing = gz.clone();
        trailing.push(0xaa);
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &trailing, 1024),
            Err(CompressStatus::CorruptStream)
        );
    }

    #[test]
    fn zlib_deflate_raw_zstd_brotli_error_cases() {
        let payload = b"the quick brown fox jumps over the lazy dog! repeated repeated repeated";

        // Zlib
        let z = dispatch(OP_DEFLATE_COMPRESS, payload, 0).expect("zlib compress");
        let mut bad_hdr = z.clone();
        bad_hdr[0] = 0x09;
        assert_eq!(
            dispatch(OP_DEFLATE_DECOMPRESS, &bad_hdr, 1024),
            Err(CompressStatus::InvalidHeader)
        );
        let mut bad_adler = z.clone();
        let last = bad_adler.len() - 1;
        bad_adler[last] ^= 1;
        assert_eq!(
            dispatch(OP_DEFLATE_DECOMPRESS, &bad_adler, 1024),
            Err(CompressStatus::ChecksumMismatch)
        );
        let mut z_trail = z.clone();
        z_trail.push(0);
        assert_eq!(
            dispatch(OP_DEFLATE_DECOMPRESS, &z_trail, 1024),
            Err(CompressStatus::CorruptStream)
        );

        // Deflate raw
        assert_eq!(
            dispatch(OP_DEFLATE_RAW_DECOMPRESS, &[], 1024),
            Err(CompressStatus::UnexpectedEof)
        );
        assert_eq!(
            dispatch(OP_DEFLATE_RAW_DECOMPRESS, &[7], 1024),
            Err(CompressStatus::CorruptStream)
        );
        let raw = dispatch(OP_DEFLATE_RAW_COMPRESS, payload, 0).expect("raw compress");
        let mut raw_trail = raw.clone();
        raw_trail.push(0);
        assert_eq!(
            dispatch(OP_DEFLATE_RAW_DECOMPRESS, &raw_trail, 1024),
            Err(CompressStatus::CorruptStream)
        );

        // Zstd
        let zst = dispatch(OP_ZSTD_COMPRESS, payload, 0).expect("zstd compress");
        assert_eq!(&zst[..4], &[0x28, 0xb5, 0x2f, 0xfd]);
        let mut bad_zst_magic = zst.clone();
        bad_zst_magic[0] = 0;
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, &bad_zst_magic, 1024),
            Err(CompressStatus::InvalidMagic)
        );
        let mut bad_zst_chk = zst.clone();
        let zlast = bad_zst_chk.len() - 1;
        bad_zst_chk[zlast] ^= 1;
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, &bad_zst_chk, 1024),
            Err(CompressStatus::ChecksumMismatch)
        );
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, &zst[..zst.len() - 2], 1024),
            Err(CompressStatus::UnexpectedEof)
        );

        // Brotli
        let br = dispatch(OP_BROTLI_COMPRESS, payload, 0).expect("brotli compress");
        assert_eq!(
            dispatch(OP_BROTLI_DECOMPRESS, &[], 1024),
            Err(CompressStatus::UnexpectedEof)
        );
        let mut bad_br = br.clone();
        bad_br[0] ^= 0xff;
        assert!(dispatch(OP_BROTLI_DECOMPRESS, &bad_br, 1024).is_err());
        assert!(dispatch(OP_BROTLI_DECOMPRESS, &br[..br.len() - 2], 1024).is_err());

        // Unsupported op
        assert_eq!(
            dispatch(99, payload, 1024),
            Err(CompressStatus::UnsupportedAlgorithm)
        );
    }

    #[cfg(feature = "c-abi")]
    #[test]
    fn c_abi_safety_and_roundtrip() {
        unsafe {
            assert_eq!(
                tky_compress_dispatch_raw(
                    OP_GZIP_COMPRESS,
                    std::ptr::null(),
                    0,
                    0,
                    std::ptr::null_mut(),
                    std::ptr::null_mut()
                ),
                CompressStatus::BackendFailure as i32
            );
            let mut ptr: *mut u8 = std::ptr::null_mut();
            let mut len: usize = 0;
            assert_eq!(
                tky_compress_dispatch_raw(
                    OP_GZIP_COMPRESS,
                    std::ptr::null(),
                    4,
                    0,
                    &mut ptr,
                    &mut len
                ),
                CompressStatus::BackendFailure as i32
            );
            assert!(ptr.is_null());
            assert_eq!(len, 0);

            // Empty input with null pointer is valid.
            assert_eq!(
                tky_compress_dispatch_raw(
                    OP_GZIP_COMPRESS,
                    std::ptr::null(),
                    0,
                    0,
                    &mut ptr,
                    &mut len
                ),
                CompressStatus::Ok as i32
            );
            assert!(!ptr.is_null() && len > 0);
            let mut out_ptr: *mut u8 = std::ptr::null_mut();
            let mut out_len: usize = 0;
            assert_eq!(
                tky_compress_dispatch_raw(
                    OP_GZIP_DECOMPRESS,
                    ptr,
                    len,
                    16,
                    &mut out_ptr,
                    &mut out_len
                ),
                CompressStatus::Ok as i32
            );
            assert!(out_ptr.is_null() && out_len == 0);
            tky_compress_free(ptr, len);
            tky_compress_free(std::ptr::null_mut(), 0);
        }
    }

    #[test]
    fn zstd_window_log_cap_and_brotli_trailing_bytes_rejected() {
        // Minimal zstd frame header declaring Window_Descriptor 0x88 (windowLog = 27 -> 128 MiB).
        let huge_win_frame: &[u8] = &[
            0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x88, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ];
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, huge_win_frame, 64 * 1024 * 1024),
            Err(CompressStatus::LimitExceeded)
        );
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, huge_win_frame, 1024),
            Err(CompressStatus::LimitExceeded)
        );

        let payload = b"brotli trailing bytes test payload";
        let br = dispatch(OP_BROTLI_COMPRESS, payload, 0).expect("brotli compress");
        let mut with_one = br.clone();
        with_one.push(0x42);
        assert_eq!(
            dispatch(OP_BROTLI_DECOMPRESS, &with_one, 1024),
            Err(CompressStatus::CorruptStream)
        );
        let mut with_many = br;
        with_many.extend(std::iter::repeat_n(0x55u8, 8192));
        assert_eq!(
            dispatch(OP_BROTLI_DECOMPRESS, &with_many, 1024),
            Err(CompressStatus::CorruptStream)
        );
    }

    #[test]
    fn explicit_compression_levels_validate_and_roundtrip() {
        let payload = large_payload();
        // Out-of-range levels and negative params return InvalidLevel (10).
        for op in [
            OP_GZIP_COMPRESS,
            OP_DEFLATE_COMPRESS,
            OP_DEFLATE_RAW_COMPRESS,
        ] {
            assert_eq!(
                dispatch(op, &payload, -1),
                Err(CompressStatus::InvalidLevel)
            );
            assert_eq!(dispatch(op, &payload, 1), Err(CompressStatus::InvalidLevel)); // level 0
            assert_eq!(
                dispatch(op, &payload, 11),
                Err(CompressStatus::InvalidLevel)
            ); // level 10
        }
        assert_eq!(
            dispatch(OP_BROTLI_COMPRESS, &payload, -1),
            Err(CompressStatus::InvalidLevel)
        );
        assert_eq!(
            dispatch(OP_BROTLI_COMPRESS, &payload, 13),
            Err(CompressStatus::InvalidLevel)
        ); // level 12
        assert_eq!(
            dispatch(OP_ZSTD_COMPRESS, &payload, -1),
            Err(CompressStatus::InvalidLevel)
        );
        assert_eq!(
            dispatch(OP_ZSTD_COMPRESS, &payload, 1),
            Err(CompressStatus::InvalidLevel)
        ); // level 0
        assert_eq!(
            dispatch(OP_ZSTD_COMPRESS, &payload, 24),
            Err(CompressStatus::InvalidLevel)
        ); // level 23

        // Gzip 1..=9 roundtrip and ratio sanity.
        let gz1 = dispatch(OP_GZIP_COMPRESS, &payload, 2).expect("gzip L1");
        let gz9 = dispatch(OP_GZIP_COMPRESS, &payload, 10).expect("gzip L9");
        assert!(gz9.len() <= gz1.len(), "gzip L9 should be <= L1");
        assert_eq!(
            dispatch(OP_GZIP_DECOMPRESS, &gz9, 1_000_000).expect("gzip L9 dec"),
            payload
        );

        // Deflate and DeflateRaw 1..=9.
        for (enc, dec) in [
            (OP_DEFLATE_COMPRESS, OP_DEFLATE_DECOMPRESS),
            (OP_DEFLATE_RAW_COMPRESS, OP_DEFLATE_RAW_DECOMPRESS),
        ] {
            for level in 1..=9i64 {
                let c = dispatch(enc, b"hello level test! hello level test!", level + 1)
                    .expect("deflate level");
                assert_eq!(
                    dispatch(dec, &c, 1024).expect("deflate dec"),
                    b"hello level test! hello level test!"
                );
            }
        }

        // Brotli 0..=11 roundtrip and ratio sanity.
        let br0 = dispatch(OP_BROTLI_COMPRESS, &payload, 1).expect("brotli L0");
        let br11 = dispatch(OP_BROTLI_COMPRESS, &payload, 12).expect("brotli L11");
        assert!(br11.len() < br0.len(), "brotli L11 should be < L0");
        assert_eq!(
            dispatch(OP_BROTLI_DECOMPRESS, &br11, 1_000_000).expect("brotli L11 dec"),
            payload
        );

        // Zstd 1..=22 roundtrip and ratio sanity.
        let z1 = dispatch(OP_ZSTD_COMPRESS, &payload, 2).expect("zstd L1");
        let z19 = dispatch(OP_ZSTD_COMPRESS, &payload, 20).expect("zstd L19");
        let z22 = dispatch(OP_ZSTD_COMPRESS, &payload, 23).expect("zstd L22");
        assert!(z19.len() <= z1.len(), "zstd L19 should be <= L1");
        assert_eq!(
            dispatch(OP_ZSTD_DECOMPRESS, &z22, 1_000_000).expect("zstd L22 dec"),
            payload
        );

        // C-ABI check for InvalidLevel (10).
        unsafe {
            let mut out_ptr: *mut u8 = std::ptr::null_mut();
            let mut out_len: usize = 0;
            assert_eq!(
                tky_compress_dispatch_raw(
                    OP_GZIP_COMPRESS,
                    payload.as_ptr(),
                    payload.len(),
                    11,
                    &mut out_ptr,
                    &mut out_len
                ),
                CompressStatus::InvalidLevel as i32
            );
            assert!(out_ptr.is_null() && out_len == 0);
        }
    }

    #[test]
    fn split_c_abi_entrypoints_isolate_codec_families() {
        let payload = b"split-entrypoint-payload-0123456789-repeat-repeat-repeat";
        unsafe {
            let call = |f: unsafe extern "C" fn(
                i64,
                *const u8,
                usize,
                i64,
                *mut *mut u8,
                *mut usize,
            ) -> i32,
                        op: i64,
                        data: &[u8],
                        limit: i64|
             -> Result<Vec<u8>, i32> {
                let mut out_ptr: *mut u8 = std::ptr::null_mut();
                let mut out_len: usize = 0;
                let st = f(
                    op,
                    data.as_ptr(),
                    data.len(),
                    limit,
                    &mut out_ptr,
                    &mut out_len,
                );
                if st != CompressStatus::Ok as i32 {
                    assert!(out_ptr.is_null() && out_len == 0);
                    return Err(st);
                }
                if out_len == 0 {
                    assert!(out_ptr.is_null());
                    return Ok(Vec::new());
                }
                let out = std::slice::from_raw_parts(out_ptr, out_len).to_vec();
                tky_compress_free(out_ptr, out_len);
                Ok(out)
            };

            // Cross-family ops must return UnsupportedAlgorithm (7).
            assert_eq!(
                call(tky_compress_flate_raw, OP_ZSTD_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );
            assert_eq!(
                call(tky_compress_flate_raw, OP_BROTLI_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );
            assert_eq!(
                call(tky_compress_zstd_raw, OP_GZIP_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );
            assert_eq!(
                call(tky_compress_zstd_raw, OP_BROTLI_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );
            assert_eq!(
                call(tky_compress_brotli_raw, OP_GZIP_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );
            assert_eq!(
                call(tky_compress_brotli_raw, OP_ZSTD_COMPRESS, payload, 0),
                Err(CompressStatus::UnsupportedAlgorithm as i32)
            );

            // Each split family roundtrips its own ops and enforces limits/levels.
            for (enc, dec) in [
                (OP_GZIP_COMPRESS, OP_GZIP_DECOMPRESS),
                (OP_DEFLATE_COMPRESS, OP_DEFLATE_DECOMPRESS),
                (OP_DEFLATE_RAW_COMPRESS, OP_DEFLATE_RAW_DECOMPRESS),
            ] {
                let c = call(tky_compress_flate_raw, enc, payload, 7).expect("flate enc");
                assert_eq!(
                    call(tky_compress_flate_raw, dec, &c, 1024).expect("flate dec"),
                    payload
                );
                assert_eq!(
                    call(tky_compress_flate_raw, dec, &c, 4),
                    Err(CompressStatus::LimitExceeded as i32)
                );
                assert_eq!(
                    call(tky_compress_flate_raw, enc, payload, 11),
                    Err(CompressStatus::InvalidLevel as i32)
                );
            }

            let zc = call(tky_compress_zstd_raw, OP_ZSTD_COMPRESS, payload, 4).expect("zstd enc");
            assert_eq!(
                call(tky_compress_zstd_raw, OP_ZSTD_DECOMPRESS, &zc, 1024).expect("zstd dec"),
                payload
            );
            assert_eq!(
                call(tky_compress_zstd_raw, OP_ZSTD_DECOMPRESS, &zc, 4),
                Err(CompressStatus::LimitExceeded as i32)
            );
            assert_eq!(
                call(tky_compress_zstd_raw, OP_ZSTD_COMPRESS, payload, 24),
                Err(CompressStatus::InvalidLevel as i32)
            );

            let bc =
                call(tky_compress_brotli_raw, OP_BROTLI_COMPRESS, payload, 5).expect("brotli enc");
            assert_eq!(
                call(tky_compress_brotli_raw, OP_BROTLI_DECOMPRESS, &bc, 1024).expect("brotli dec"),
                payload
            );
            assert_eq!(
                call(tky_compress_brotli_raw, OP_BROTLI_DECOMPRESS, &bc, 4),
                Err(CompressStatus::LimitExceeded as i32)
            );
            assert_eq!(
                call(tky_compress_brotli_raw, OP_BROTLI_COMPRESS, payload, 13),
                Err(CompressStatus::InvalidLevel as i32)
            );
        }
    }

    #[cfg(feature = "c-abi")]
    #[test]
    fn c_abi_wrapper_catches_panics() {
        let mut out_ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: usize = 0;
        let rc = unsafe {
            run_c_abi(b"x".as_ptr(), 1, &mut out_ptr, &mut out_len, |_| {
                panic!("simulated compress panic")
            })
        };
        assert_eq!(rc, CompressStatus::BackendFailure as i32);
        assert!(out_ptr.is_null());
        assert_eq!(out_len, 0);
    }
}
