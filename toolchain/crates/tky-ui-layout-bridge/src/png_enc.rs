//! Pure-Rust RGBA8 PNG encoder using zlib-stored deflate blocks.

const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
const MAX_DEFLATE_BLOCK: usize = u16::MAX as usize;
const ADLER_MOD: u32 = 65_521;

const CRC32_TABLE: [u32; 256] = {
    let mut table = [0u32; 256];
    let mut idx = 0usize;
    while idx < 256 {
        let mut crc = idx as u32;
        let mut bit = 0usize;
        while bit < 8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
            bit += 1;
        }
        table[idx] = crc;
        idx += 1;
    }
    table
};

/// Validated RGBA8 image frame passed into the PNG encoder.
pub(crate) struct RgbaFrame<'a> {
    width: u32,
    height: u32,
    pixels: &'a [u8],
}

impl<'a> RgbaFrame<'a> {
    pub(crate) fn try_new(width: u32, height: u32, pixels: &'a [u8]) -> Option<Self> {
        if width == 0 || height == 0 {
            return None;
        }
        let expected_len = (width as usize)
            .checked_mul(height as usize)?
            .checked_mul(4)?;
        if pixels.len() != expected_len {
            return None;
        }
        Some(Self {
            width,
            height,
            pixels,
        })
    }
}

pub(crate) fn crc32_bytes(bytes: &[u8]) -> u32 {
    crc32_update(0xFFFF_FFFF, bytes) ^ 0xFFFF_FFFF
}

fn crc32_update(mut crc: u32, bytes: &[u8]) -> u32 {
    for &byte in bytes {
        let idx = ((crc ^ (byte as u32)) & 0xFF) as usize;
        crc = (crc >> 8) ^ CRC32_TABLE[idx];
    }
    crc
}

pub(crate) fn adler32(bytes: &[u8]) -> u32 {
    let mut s1 = 1u32;
    let mut s2 = 0u32;
    for &byte in bytes {
        s1 = (s1 + (byte as u32)) % ADLER_MOD;
        s2 = (s2 + s1) % ADLER_MOD;
    }
    (s2 << 16) | s1
}

fn write_chunk(out: &mut Vec<u8>, chunk_type: [u8; 4], data: &[u8]) -> Option<()> {
    let len = u32::try_from(data.len()).ok()?;
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(&chunk_type);
    out.extend_from_slice(data);
    let crc = crc32_update(crc32_update(0xFFFF_FFFF, &chunk_type), data) ^ 0xFFFF_FFFF;
    out.extend_from_slice(&crc.to_be_bytes());
    Some(())
}

fn encode_zlib_stored(raw: &[u8]) -> Vec<u8> {
    let block_count = raw.len().div_ceil(MAX_DEFLATE_BLOCK).max(1);
    let mut zlib = Vec::with_capacity(2 + raw.len() + block_count * 5 + 4);
    // CMF=0x78 (deflate, 32K window), FLG=0x01 (fastest; 0x7801 % 31 == 0).
    zlib.push(0x78);
    zlib.push(0x01);

    if raw.is_empty() {
        zlib.push(0x01);
        zlib.extend_from_slice(&0u16.to_le_bytes());
        zlib.extend_from_slice(&(!0u16).to_le_bytes());
    } else {
        let mut offset = 0usize;
        while offset < raw.len() {
            let remaining = raw.len() - offset;
            let chunk_len = remaining.min(MAX_DEFLATE_BLOCK);
            let is_final = offset + chunk_len == raw.len();
            let bfinal = u8::from(is_final);
            let len_u16 = chunk_len as u16;
            let nlen_u16 = !len_u16;

            zlib.push(bfinal);
            zlib.extend_from_slice(&len_u16.to_le_bytes());
            zlib.extend_from_slice(&nlen_u16.to_le_bytes());
            zlib.extend_from_slice(&raw[offset..offset + chunk_len]);
            offset += chunk_len;
        }
    }

    let checksum = adler32(raw);
    zlib.extend_from_slice(&checksum.to_be_bytes());
    zlib
}

pub(crate) fn encode_rgba8(frame: &RgbaFrame<'_>) -> Option<Vec<u8>> {
    let row_bytes = (frame.width as usize).checked_mul(4)?;
    let scanline_len = row_bytes.checked_add(1)?;
    let raw_len = (frame.height as usize).checked_mul(scanline_len)?;

    let mut raw = Vec::with_capacity(raw_len);
    for row in 0..(frame.height as usize) {
        let start = row * row_bytes;
        raw.push(0u8); // Filter type 0: None
        raw.extend_from_slice(&frame.pixels[start..start + row_bytes]);
    }

    let zlib = encode_zlib_stored(&raw);

    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&frame.width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&frame.height.to_be_bytes());
    ihdr[8] = 8; // Bit depth
    ihdr[9] = 6; // Color type: RGBA
    ihdr[10] = 0; // Compression: deflate
    ihdr[11] = 0; // Filter: adaptive
    ihdr[12] = 0; // Interlace: none

    let mut png = Vec::with_capacity(PNG_SIGNATURE.len() + 25 + zlib.len() + 12 + 12);
    png.extend_from_slice(&PNG_SIGNATURE);
    write_chunk(&mut png, *b"IHDR", &ihdr)?;
    write_chunk(&mut png, *b"IDAT", &zlib)?;
    write_chunk(&mut png, *b"IEND", &[])?;
    Some(png)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_chunk(bytes: &[u8], offset: usize) -> Option<([u8; 4], &[u8], usize)> {
        let len_bytes: [u8; 4] = bytes.get(offset..offset + 4)?.try_into().ok()?;
        let len = u32::from_be_bytes(len_bytes) as usize;
        let type_bytes: [u8; 4] = bytes.get(offset + 4..offset + 8)?.try_into().ok()?;
        let data_start = offset + 8;
        let data_end = data_start.checked_add(len)?;
        let data = bytes.get(data_start..data_end)?;
        let crc_bytes: [u8; 4] = bytes.get(data_end..data_end + 4)?.try_into().ok()?;
        let stored_crc = u32::from_be_bytes(crc_bytes);
        let computed_crc = crc32_update(crc32_update(0xFFFF_FFFF, &type_bytes), data) ^ 0xFFFF_FFFF;
        assert_eq!(stored_crc, computed_crc, "chunk CRC32 mismatch");
        Some((type_bytes, data, data_end + 4))
    }

    fn verify_zlib_stored(zlib: &[u8]) -> Vec<u8> {
        assert!(zlib.len() >= 6);
        assert_eq!(zlib[0], 0x78);
        assert_eq!(zlib[1], 0x01);
        assert_eq!((u16::from(zlib[0]) * 256 + u16::from(zlib[1])) % 31, 0);

        let mut pos = 2usize;
        let mut raw = Vec::new();
        loop {
            let header = zlib[pos];
            let bfinal = header & 0x01;
            let btype = (header >> 1) & 0x03;
            assert_eq!(btype, 0, "expected stored deflate block");
            let len = u16::from_le_bytes([zlib[pos + 1], zlib[pos + 2]]);
            let nlen = u16::from_le_bytes([zlib[pos + 3], zlib[pos + 4]]);
            assert_eq!(len, !nlen, "deflate LEN/NLEN mismatch");
            pos += 5;
            raw.extend_from_slice(&zlib[pos..pos + (len as usize)]);
            pos += len as usize;
            if bfinal == 1 {
                break;
            }
        }
        assert_eq!(pos + 4, zlib.len(), "trailing bytes after zlib stream");
        let stored_adler =
            u32::from_be_bytes([zlib[pos], zlib[pos + 1], zlib[pos + 2], zlib[pos + 3]]);
        assert_eq!(stored_adler, adler32(&raw));
        raw
    }

    #[test]
    fn encodes_valid_small_png_with_crc_and_adler() {
        let pixels = [
            255, 0, 0, 255, 0, 255, 0, 128, // row 0
            0, 0, 255, 255, 255, 255, 255, 0, // row 1
        ];
        let Some(frame) = RgbaFrame::try_new(2, 2, &pixels) else {
            panic!("frame should be valid");
        };
        let Some(png) = encode_rgba8(&frame) else {
            panic!("encode should succeed");
        };

        assert_eq!(&png[..8], &PNG_SIGNATURE);

        let Some((t1, ihdr, next1)) = parse_chunk(&png, 8) else {
            panic!("IHDR chunk missing");
        };
        assert_eq!(&t1, b"IHDR");
        assert_eq!(ihdr.len(), 13);
        assert_eq!(&ihdr[0..4], &2u32.to_be_bytes());
        assert_eq!(&ihdr[4..8], &2u32.to_be_bytes());
        assert_eq!(&ihdr[8..13], &[8, 6, 0, 0, 0]);

        let Some((t2, idat, next2)) = parse_chunk(&png, next1) else {
            panic!("IDAT chunk missing");
        };
        assert_eq!(&t2, b"IDAT");
        let raw = verify_zlib_stored(idat);
        assert_eq!(raw.len(), 2 * (1 + 8));
        assert_eq!(raw[0], 0);
        assert_eq!(&raw[1..9], &pixels[0..8]);
        assert_eq!(raw[9], 0);
        assert_eq!(&raw[10..18], &pixels[8..16]);

        let Some((t3, iend, next3)) = parse_chunk(&png, next2) else {
            panic!("IEND chunk missing");
        };
        assert_eq!(&t3, b"IEND");
        assert!(iend.is_empty());
        assert_eq!(next3, png.len());
    }

    #[test]
    fn splits_large_scanlines_across_65535_byte_blocks() {
        // 128 * 130 * 4 + 130 = 66,690 bytes (> 65,535 -> 2 deflate blocks).
        let width = 128u32;
        let height = 130u32;
        let pixels = vec![0xABu8; (width * height * 4) as usize];
        let Some(frame) = RgbaFrame::try_new(width, height, &pixels) else {
            panic!("frame should be valid");
        };
        let Some(png) = encode_rgba8(&frame) else {
            panic!("encode should succeed");
        };
        let Some((_, _, next1)) = parse_chunk(&png, 8) else {
            panic!("IHDR missing");
        };
        let Some((t2, idat, _)) = parse_chunk(&png, next1) else {
            panic!("IDAT missing");
        };
        assert_eq!(&t2, b"IDAT");
        // First stored block must be non-final (0x00) with length 65535.
        assert_eq!(idat[2], 0x00);
        assert_eq!(u16::from_le_bytes([idat[3], idat[4]]), 65_535);
        let raw = verify_zlib_stored(idat);
        assert_eq!(raw.len(), 130 * (1 + 128 * 4));
    }

    #[test]
    fn known_crc32_and_adler32_vectors() {
        assert_eq!(crc32_bytes(b"123456789"), 0xCBF4_3926);
        assert_eq!(adler32(b"Wikipedia"), 0x11E6_0398);
    }

    #[test]
    fn rejects_mismatched_frame_dimensions() {
        assert!(RgbaFrame::try_new(0, 4, &[]).is_none());
        assert!(RgbaFrame::try_new(2, 2, &[0u8; 15]).is_none());
    }

    #[test]
    fn empty_stored_stream_has_final_block_and_adler_one() {
        assert_eq!(
            super::encode_zlib_stored(&[]),
            [120, 1, 1, 0, 0, 255, 255, 0, 0, 0, 1]
        );
    }
}
