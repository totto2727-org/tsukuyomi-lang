use std::io::{self, ErrorKind as IoErrorKind, Read, Write};

use flate2::bufread::GzDecoder;
use flate2::read::DeflateDecoder;
use flate2::write::{DeflateEncoder, GzEncoder, ZlibEncoder};
use flate2::{Compression, Crc, Decompress, FlushDecompress, Status};
use shiguredo_zstd::decoder::Decoder as ZstdDecoder;
use shiguredo_zstd::encoder::{EncoderOptions as ZstdEncoderOptions, encode_with_options};
use shiguredo_zstd::error::Error as ZstdError;

const READ_CHUNK_SIZE: usize = 16 * 1024;
const BROTLI_BUF_SIZE: usize = 4096;
const BROTLI_QUALITY: u32 = 6;
const BROTLI_LGWIN: u32 = 22;
const ZSTD_MIN_LEVEL: i32 = 1;
const ZSTD_MAX_LEVEL: i32 = 22;
const ZSTD_BALANCED_LEVEL: i32 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Algorithm {
    Gzip,
    Deflate,
    DeflateRaw,
    Zstd,
    Brotli,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    UnexpectedEof,
    InvalidMagic,
    InvalidHeader,
    ChecksumMismatch,
    LengthMismatch,
    LimitExceeded,
    UnsupportedAlgorithm,
    CorruptStream,
    BackendFailure,
    InvalidLevel,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompressError {
    kind: ErrorKind,
    message: String,
}

impl CompressError {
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

/// Validated Zstandard compression level (`1..=22`).
///
/// `shiguredo_zstd` provides a single balanced encoder profile without a level
/// argument, so callers validate requested levels here before mapping to the
/// balanced RFC 8878 encoder.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ZstdCompressionLevel(i32);

impl ZstdCompressionLevel {
    pub const fn balanced() -> Self {
        Self(ZSTD_BALANCED_LEVEL)
    }

    pub fn get(self) -> i32 {
        self.0
    }
}

impl TryFrom<i32> for ZstdCompressionLevel {
    type Error = CompressError;

    fn try_from(value: i32) -> Result<Self, Self::Error> {
        if !(ZSTD_MIN_LEVEL..=ZSTD_MAX_LEVEL).contains(&value) {
            return Err(CompressError::new(
                ErrorKind::UnsupportedAlgorithm,
                "zstd compression level must be in 1..=22",
            ));
        }
        Ok(Self(value))
    }
}

#[derive(Debug)]
enum ReadBoundedError {
    LimitExceeded,
    Io(io::Error),
}

fn read_bounded<R: Read>(reader: R, limit: usize) -> Result<Vec<u8>, ReadBoundedError> {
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
            Err(e) if e.kind() == IoErrorKind::Interrupted => continue,
            Err(e) => return Err(ReadBoundedError::Io(e)),
        }
    }
}

fn parse_limit(max_bytes: u64) -> usize {
    usize::try_from(max_bytes).unwrap_or(usize::MAX)
}

fn err_default(kind: ErrorKind) -> CompressError {
    let msg = match kind {
        ErrorKind::UnexpectedEof => "unexpected end of compressed stream",
        ErrorKind::InvalidMagic => "invalid compression frame magic",
        ErrorKind::InvalidHeader => "invalid compression frame header",
        ErrorKind::ChecksumMismatch => "compressed stream checksum mismatch",
        ErrorKind::LengthMismatch => "compressed stream length mismatch",
        ErrorKind::LimitExceeded => "decompression output limit exceeded",
        ErrorKind::UnsupportedAlgorithm => "compression algorithm unsupported on this target",
        ErrorKind::CorruptStream => "corrupt compressed stream",
        ErrorKind::BackendFailure => "compression backend operation failed",
        ErrorKind::InvalidLevel => "compression level out of valid range",
    };
    CompressError::new(kind, msg)
}

fn classify_gzip_io_error(err: &io::Error) -> ErrorKind {
    let msg = err.to_string().to_ascii_lowercase();
    if msg.contains("checksum") || msg.contains("data check") || msg.contains("crc") {
        ErrorKind::ChecksumMismatch
    } else if msg.contains("length") || msg.contains("isize") {
        ErrorKind::LengthMismatch
    } else if msg.contains("header") || msg.contains("method") {
        ErrorKind::InvalidHeader
    } else if err.kind() == IoErrorKind::UnexpectedEof
        || msg.contains("unexpected eof")
        || msg.contains("end of file")
        || msg.contains("truncated")
    {
        ErrorKind::UnexpectedEof
    } else {
        ErrorKind::CorruptStream
    }
}

fn classify_deflate_raw_io_error(err: &io::Error) -> ErrorKind {
    let msg = err.to_string().to_ascii_lowercase();
    if err.kind() == IoErrorKind::UnexpectedEof
        || msg.contains("unexpected eof")
        || msg.contains("end of file")
        || msg.contains("truncated")
    {
        ErrorKind::UnexpectedEof
    } else {
        ErrorKind::CorruptStream
    }
}

fn classify_zstd_error(err: ZstdError) -> CompressError {
    let kind = match err {
        ZstdError::UnexpectedEof | ZstdError::EmptyInput => ErrorKind::UnexpectedEof,
        ZstdError::BadMagicNumber => ErrorKind::InvalidMagic,
        ZstdError::BadFrameHeader | ZstdError::DictionaryMismatch => ErrorKind::InvalidHeader,
        ZstdError::ChecksumMismatch => ErrorKind::ChecksumMismatch,
        ZstdError::FrameContentSizeMismatch => ErrorKind::LengthMismatch,
        ZstdError::WindowTooLarge | ZstdError::OutputTooLarge => ErrorKind::LimitExceeded,
        ZstdError::BadBlockHeader
        | ZstdError::BadLiteralsSection
        | ZstdError::BadSequencesSection
        | ZstdError::BadFseTable
        | ZstdError::BadHuffmanTable
        | ZstdError::BadOffset
        | ZstdError::IncompleteBitstream
        | ZstdError::BadDictionary => ErrorKind::CorruptStream,
    };
    CompressError::new(kind, err.to_string())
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

fn gzip_compress(input: &[u8]) -> Result<Vec<u8>, CompressError> {
    let mut enc = GzEncoder::new(Vec::new(), Compression::default());
    enc.write_all(input)
        .map_err(|_| err_default(ErrorKind::BackendFailure))?;
    enc.finish()
        .map_err(|_| err_default(ErrorKind::BackendFailure))
}

fn classify_gzip_trailer_mismatch(input: &[u8], out: &[u8]) -> ErrorKind {
    if input.len() >= 18 {
        let n = input.len();
        let expected_crc =
            u32::from_le_bytes([input[n - 8], input[n - 7], input[n - 6], input[n - 5]]);
        let expected_len =
            u32::from_le_bytes([input[n - 4], input[n - 3], input[n - 2], input[n - 1]]);
        let mut crc = Crc::new();
        crc.update(out);
        if crc.sum() != expected_crc {
            return ErrorKind::ChecksumMismatch;
        }
        if crc.amount() != expected_len {
            return ErrorKind::LengthMismatch;
        }
    }
    ErrorKind::ChecksumMismatch
}

fn gzip_decompress(input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    let limit = parse_limit(max_bytes);
    if input.len() >= 2 && (input[0] != 0x1f || input[1] != 0x8b) {
        return Err(err_default(ErrorKind::InvalidMagic));
    }
    if input.len() < 18 {
        return Err(err_default(ErrorKind::UnexpectedEof));
    }
    if input[2] != 8 {
        return Err(err_default(ErrorKind::InvalidHeader));
    }
    let mut dec = GzDecoder::new(io::Cursor::new(input));
    let mut out = Vec::new();
    match read_bounded_into(&mut dec, limit, &mut out) {
        Ok(()) => {}
        Err(ReadBoundedError::LimitExceeded) => {
            return Err(err_default(ErrorKind::LimitExceeded));
        }
        Err(ReadBoundedError::Io(e)) => {
            let msg = e.to_string().to_ascii_lowercase();
            if msg.contains("matching checksum") {
                return Err(err_default(classify_gzip_trailer_mismatch(input, &out)));
            }
            return Err(err_default(classify_gzip_io_error(&e)));
        }
    }
    if dec.into_inner().position() as usize != input.len() {
        return Err(err_default(ErrorKind::CorruptStream));
    }
    Ok(out)
}

fn zlib_compress(input: &[u8]) -> Result<Vec<u8>, CompressError> {
    let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
    enc.write_all(input)
        .map_err(|_| err_default(ErrorKind::BackendFailure))?;
    enc.finish()
        .map_err(|_| err_default(ErrorKind::BackendFailure))
}

fn zlib_decompress(input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    let limit = parse_limit(max_bytes);
    if input.len() < 6 {
        return Err(err_default(ErrorKind::UnexpectedEof));
    }
    let cmf = input[0];
    let flg = input[1];
    if (cmf & 0x0f) != 8
        || (cmf >> 4) > 7
        || ((u16::from(cmf) * 256 + u16::from(flg)) % 31) != 0
        || (flg & 0x20) != 0
    {
        return Err(err_default(ErrorKind::InvalidHeader));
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
                    return Err(err_default(ErrorKind::ChecksumMismatch));
                }
                return Err(err_default(ErrorKind::CorruptStream));
            }
        };
        let produced = (dec.total_out() - out_before) as usize;
        let consumed = (dec.total_in() - in_before) as usize;
        if produced > 0 {
            let next_len = match out.len().checked_add(produced) {
                Some(v) => v,
                None => return Err(err_default(ErrorKind::LimitExceeded)),
            };
            if next_len > limit {
                return Err(err_default(ErrorKind::LimitExceeded));
            }
            out.extend_from_slice(&chunk[..produced]);
        }
        match status {
            Status::StreamEnd => break,
            Status::Ok | Status::BufError => {
                if produced == 0 && consumed == 0 {
                    return Err(err_default(ErrorKind::UnexpectedEof));
                }
            }
        }
    }
    if dec.total_in() as usize != input.len() {
        return Err(err_default(ErrorKind::CorruptStream));
    }
    Ok(out)
}

fn deflate_raw_compress(input: &[u8]) -> Result<Vec<u8>, CompressError> {
    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
    enc.write_all(input)
        .map_err(|_| err_default(ErrorKind::BackendFailure))?;
    enc.finish()
        .map_err(|_| err_default(ErrorKind::BackendFailure))
}

fn deflate_raw_decompress(input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    let limit = parse_limit(max_bytes);
    if input.is_empty() {
        return Err(err_default(ErrorKind::UnexpectedEof));
    }
    let mut dec = DeflateDecoder::new(input);
    let out = match read_bounded(&mut dec, limit) {
        Ok(v) => v,
        Err(ReadBoundedError::LimitExceeded) => {
            return Err(err_default(ErrorKind::LimitExceeded));
        }
        Err(ReadBoundedError::Io(e)) => {
            return Err(err_default(classify_deflate_raw_io_error(&e)));
        }
    };
    if dec.total_in() as usize != input.len() {
        return Err(err_default(ErrorKind::CorruptStream));
    }
    Ok(out)
}

pub fn compress_zstd_with_level(
    input: &[u8],
    _level: ZstdCompressionLevel,
) -> Result<Vec<u8>, CompressError> {
    let options = ZstdEncoderOptions {
        write_content_size: true,
        write_checksum: true,
    };
    encode_with_options(input, options).map_err(classify_zstd_error)
}

fn zstd_compress(input: &[u8]) -> Result<Vec<u8>, CompressError> {
    compress_zstd_with_level(input, ZstdCompressionLevel::balanced())
}

fn zstd_decompress(input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    let limit = parse_limit(max_bytes);
    if input.len() < 4 {
        return Err(err_default(ErrorKind::UnexpectedEof));
    }
    if !is_zstd_magic(input) {
        return Err(err_default(ErrorKind::InvalidMagic));
    }
    let mut decoder = ZstdDecoder::new();
    let mut out = Vec::new();
    decoder
        .decompress(input, &mut out, limit)
        .map_err(classify_zstd_error)?;
    Ok(out)
}

fn brotli_compress(input: &[u8]) -> Result<Vec<u8>, CompressError> {
    let mut out = Vec::new();
    {
        let mut enc =
            brotli::CompressorWriter::new(&mut out, BROTLI_BUF_SIZE, BROTLI_QUALITY, BROTLI_LGWIN);
        enc.write_all(input)
            .map_err(|_| err_default(ErrorKind::BackendFailure))?;
        enc.flush()
            .map_err(|_| err_default(ErrorKind::BackendFailure))?;
    }
    Ok(out)
}

fn brotli_decompress(input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    let limit = parse_limit(max_bytes);
    if input.is_empty() {
        return Err(err_default(ErrorKind::UnexpectedEof));
    }
    let mut state = brotli::BrotliState::new(
        brotli::reader::StandardAlloc::default(),
        brotli::reader::StandardAlloc::default(),
        brotli::reader::StandardAlloc::default(),
    );
    let mut avail_in = input.len();
    let mut input_offset = 0usize;
    let mut total_out = 0usize;
    let mut chunk = vec![0u8; BROTLI_BUF_SIZE];
    let mut out = Vec::new();
    loop {
        let mut avail_out = chunk.len();
        let mut output_offset = 0usize;
        let res = brotli::BrotliDecompressStream(
            &mut avail_in,
            &mut input_offset,
            input,
            &mut avail_out,
            &mut output_offset,
            &mut chunk,
            &mut total_out,
            &mut state,
        );
        if output_offset > 0 {
            let next_len = match out.len().checked_add(output_offset) {
                Some(v) => v,
                None => return Err(err_default(ErrorKind::LimitExceeded)),
            };
            if next_len > limit {
                return Err(err_default(ErrorKind::LimitExceeded));
            }
            out.extend_from_slice(&chunk[..output_offset]);
        }
        match res {
            brotli::BrotliResult::NeedsMoreOutput => continue,
            brotli::BrotliResult::NeedsMoreInput => {
                return Err(err_default(ErrorKind::UnexpectedEof));
            }
            brotli::BrotliResult::ResultFailure => {
                return Err(err_default(ErrorKind::CorruptStream));
            }
            brotli::BrotliResult::ResultSuccess => {
                if avail_in != 0 || input_offset != input.len() {
                    return Err(err_default(ErrorKind::CorruptStream));
                }
                return Ok(out);
            }
        }
    }
}

pub fn compress_with_level(
    alg: Algorithm,
    input: &[u8],
    level: i32,
) -> Result<Vec<u8>, CompressError> {
    match alg {
        Algorithm::Gzip => {
            if !(1..=9).contains(&level) {
                return Err(err_default(ErrorKind::InvalidLevel));
            }
            let mut enc = GzEncoder::new(Vec::new(), Compression::new(level as u32));
            enc.write_all(input)
                .map_err(|_| err_default(ErrorKind::BackendFailure))?;
            enc.finish()
                .map_err(|_| err_default(ErrorKind::BackendFailure))
        }
        Algorithm::Deflate => {
            if !(1..=9).contains(&level) {
                return Err(err_default(ErrorKind::InvalidLevel));
            }
            let mut enc = ZlibEncoder::new(Vec::new(), Compression::new(level as u32));
            enc.write_all(input)
                .map_err(|_| err_default(ErrorKind::BackendFailure))?;
            enc.finish()
                .map_err(|_| err_default(ErrorKind::BackendFailure))
        }
        Algorithm::DeflateRaw => {
            if !(1..=9).contains(&level) {
                return Err(err_default(ErrorKind::InvalidLevel));
            }
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::new(level as u32));
            enc.write_all(input)
                .map_err(|_| err_default(ErrorKind::BackendFailure))?;
            enc.finish()
                .map_err(|_| err_default(ErrorKind::BackendFailure))
        }
        Algorithm::Zstd => {
            let zlevel = ZstdCompressionLevel::try_from(level)
                .map_err(|_| err_default(ErrorKind::InvalidLevel))?;
            compress_zstd_with_level(input, zlevel)
        }
        Algorithm::Brotli => {
            if !(0..=11).contains(&level) {
                return Err(err_default(ErrorKind::InvalidLevel));
            }
            let mut out = Vec::new();
            {
                let mut enc = brotli::CompressorWriter::new(
                    &mut out,
                    BROTLI_BUF_SIZE,
                    level as u32,
                    BROTLI_LGWIN,
                );
                enc.write_all(input)
                    .map_err(|_| err_default(ErrorKind::BackendFailure))?;
                enc.flush()
                    .map_err(|_| err_default(ErrorKind::BackendFailure))?;
            }
            Ok(out)
        }
    }
}

pub fn compress(alg: Algorithm, input: &[u8]) -> Result<Vec<u8>, CompressError> {
    match alg {
        Algorithm::Gzip => gzip_compress(input),
        Algorithm::Deflate => zlib_compress(input),
        Algorithm::DeflateRaw => deflate_raw_compress(input),
        Algorithm::Zstd => zstd_compress(input),
        Algorithm::Brotli => brotli_compress(input),
    }
}

pub fn decompress(alg: Algorithm, input: &[u8], max_bytes: u64) -> Result<Vec<u8>, CompressError> {
    match alg {
        Algorithm::Gzip => gzip_decompress(input, max_bytes),
        Algorithm::Deflate => zlib_decompress(input, max_bytes),
        Algorithm::DeflateRaw => deflate_raw_decompress(input, max_bytes),
        Algorithm::Zstd => zstd_decompress(input, max_bytes),
        Algorithm::Brotli => brotli_decompress(input, max_bytes),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL_ALGS: &[(Algorithm, &str)] = &[
        (Algorithm::Gzip, "gzip"),
        (Algorithm::Deflate, "deflate"),
        (Algorithm::DeflateRaw, "deflate-raw"),
        (Algorithm::Zstd, "zstd"),
        (Algorithm::Brotli, "brotli"),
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
    fn zstd_level_validation() {
        assert_eq!(ZstdCompressionLevel::balanced().get(), 3);
        assert!(ZstdCompressionLevel::try_from(1).is_ok());
        assert!(ZstdCompressionLevel::try_from(22).is_ok());
        assert_eq!(
            ZstdCompressionLevel::try_from(0).unwrap_err().kind(),
            ErrorKind::UnsupportedAlgorithm
        );
        assert_eq!(
            ZstdCompressionLevel::try_from(23).unwrap_err().kind(),
            ErrorKind::UnsupportedAlgorithm
        );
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
        for &(alg, name) in ALL_ALGS {
            for payload in payloads {
                let comp = compress(alg, payload).unwrap_or_else(|e| panic!("{name} enc: {e:?}"));
                let out = decompress(alg, &comp, 67_108_864)
                    .unwrap_or_else(|e| panic!("{name} dec: {e:?}"));
                assert_eq!(&out, payload, "{name} roundtrip mismatch");
            }
        }
    }

    #[test]
    fn decompression_bomb_and_limit_boundaries() {
        let bomb = vec![b'A'; 1_048_576];
        let small = b"exact-boundary-payload";
        let one = b"x";
        for &(alg, name) in ALL_ALGS {
            let comp_bomb = compress(alg, &bomb).expect("compress bomb");
            assert!(comp_bomb.len() < bomb.len(), "{name} should compress bomb");
            assert_eq!(
                decompress(alg, &comp_bomb, 512).unwrap_err().kind(),
                ErrorKind::LimitExceeded,
                "{name} bomb must fail at 512"
            );

            let comp_small = compress(alg, small).expect("compress small");
            assert_eq!(
                decompress(alg, &comp_small, small.len() as u64).expect("exact limit"),
                small,
                "{name} exact limit must succeed"
            );
            assert_eq!(
                decompress(alg, &comp_small, (small.len() - 1) as u64)
                    .unwrap_err()
                    .kind(),
                ErrorKind::LimitExceeded,
                "{name} len-1 limit must fail"
            );

            let comp_empty = compress(alg, b"").expect("compress empty");
            assert_eq!(
                decompress(alg, &comp_empty, 0).expect("limit 0 empty"),
                Vec::<u8>::new(),
                "{name} empty with limit 0 must succeed"
            );
            let comp_one = compress(alg, one).expect("compress one");
            assert_eq!(
                decompress(alg, &comp_one, 0).unwrap_err().kind(),
                ErrorKind::LimitExceeded,
                "{name} 1-byte with limit 0 must fail"
            );
        }
    }

    #[test]
    fn error_classification_matches_contract() {
        let payload = b"fsl-replay-payload-tsukuyomi-tsukuyomi repeated repeated repeated";

        // gzip
        let gz = compress(Algorithm::Gzip, payload).expect("gzip compress");
        let mut bad_magic = gz.clone();
        bad_magic[0] = 0;
        assert_eq!(
            decompress(Algorithm::Gzip, &bad_magic, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidMagic
        );
        let mut bad_method = gz.clone();
        bad_method[2] = 9;
        assert_eq!(
            decompress(Algorithm::Gzip, &bad_method, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidHeader
        );
        let mut bad_crc = gz.clone();
        let crc_idx = bad_crc.len() - 5;
        bad_crc[crc_idx] ^= 1;
        assert_eq!(
            decompress(Algorithm::Gzip, &bad_crc, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::ChecksumMismatch
        );
        let mut bad_len = gz.clone();
        let len_idx = bad_len.len() - 1;
        bad_len[len_idx] ^= 1;
        assert_eq!(
            decompress(Algorithm::Gzip, &bad_len, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::LengthMismatch
        );
        assert_eq!(
            decompress(Algorithm::Gzip, &gz[..gz.len() - 3], 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::UnexpectedEof
        );
        let mut gz_trail = gz.clone();
        gz_trail.push(0xaa);
        assert_eq!(
            decompress(Algorithm::Gzip, &gz_trail, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::CorruptStream
        );

        // deflate (zlib)
        let z = compress(Algorithm::Deflate, payload).expect("zlib compress");
        let mut bad_hdr = z.clone();
        bad_hdr[0] = 0x09;
        assert_eq!(
            decompress(Algorithm::Deflate, &bad_hdr, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidHeader
        );
        let mut bad_adler = z.clone();
        let last = bad_adler.len() - 1;
        bad_adler[last] ^= 1;
        assert_eq!(
            decompress(Algorithm::Deflate, &bad_adler, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::ChecksumMismatch
        );
        let mut z_trail = z.clone();
        z_trail.push(0);
        assert_eq!(
            decompress(Algorithm::Deflate, &z_trail, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::CorruptStream
        );

        // deflate-raw
        assert_eq!(
            decompress(Algorithm::DeflateRaw, &[], 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::UnexpectedEof
        );
        let raw = compress(Algorithm::DeflateRaw, payload).expect("raw compress");
        let mut raw_trail = raw.clone();
        raw_trail.push(0);
        assert_eq!(
            decompress(Algorithm::DeflateRaw, &raw_trail, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::CorruptStream
        );

        // zstd
        let zst = compress(Algorithm::Zstd, payload).expect("zstd compress");
        assert_eq!(&zst[..4], &[0x28, 0xb5, 0x2f, 0xfd]);
        let mut bad_zst_magic = zst.clone();
        bad_zst_magic[0] = 0;
        assert_eq!(
            decompress(Algorithm::Zstd, &bad_zst_magic, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidMagic
        );
        let mut bad_zst_chk = zst.clone();
        let zlast = bad_zst_chk.len() - 1;
        bad_zst_chk[zlast] ^= 1;
        assert_eq!(
            decompress(Algorithm::Zstd, &bad_zst_chk, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::ChecksumMismatch
        );
        assert_eq!(
            decompress(Algorithm::Zstd, &zst[..zst.len() - 2], 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::UnexpectedEof
        );

        // brotli
        let br = compress(Algorithm::Brotli, payload).expect("brotli compress");
        assert_eq!(
            decompress(Algorithm::Brotli, &[], 1024).unwrap_err().kind(),
            ErrorKind::UnexpectedEof
        );
        let mut bad_br = br.clone();
        bad_br[0] ^= 0xff;
        assert!(decompress(Algorithm::Brotli, &bad_br, 1024).is_err());
        assert!(decompress(Algorithm::Brotli, &br[..br.len() - 2], 1024).is_err());
        let mut br_trail = br.clone();
        br_trail.push(0);
        assert_eq!(
            decompress(Algorithm::Brotli, &br_trail, 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::CorruptStream
        );
    }

    #[test]
    fn compress_with_level_validates_and_roundtrips() {
        let payload = large_payload();
        assert_eq!(
            compress_with_level(Algorithm::Gzip, &payload, 0)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        assert_eq!(
            compress_with_level(Algorithm::Gzip, &payload, 10)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        assert_eq!(
            compress_with_level(Algorithm::Brotli, &payload, -1)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        assert_eq!(
            compress_with_level(Algorithm::Brotli, &payload, 12)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        assert_eq!(
            compress_with_level(Algorithm::Zstd, &payload, 0)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        assert_eq!(
            compress_with_level(Algorithm::Zstd, &payload, 23)
                .unwrap_err()
                .kind(),
            ErrorKind::InvalidLevel
        );
        let gz1 = compress_with_level(Algorithm::Gzip, &payload, 1).expect("gzip L1");
        let gz9 = compress_with_level(Algorithm::Gzip, &payload, 9).expect("gzip L9");
        assert!(gz9.len() <= gz1.len());
        assert_eq!(
            decompress(Algorithm::Gzip, &gz9, 1_000_000).expect("gzip L9 dec"),
            payload
        );
        let br0 = compress_with_level(Algorithm::Brotli, &payload, 0).expect("brotli L0");
        let br11 = compress_with_level(Algorithm::Brotli, &payload, 11).expect("brotli L11");
        assert!(br11.len() < br0.len());
        assert_eq!(
            decompress(Algorithm::Brotli, &br11, 1_000_000).expect("brotli L11 dec"),
            payload
        );
        let z19 = compress_with_level(Algorithm::Zstd, &payload, 19).expect("zstd L19");
        assert_eq!(
            decompress(Algorithm::Zstd, &z19, 1_000_000).expect("zstd L19 dec"),
            payload
        );
    }
}
