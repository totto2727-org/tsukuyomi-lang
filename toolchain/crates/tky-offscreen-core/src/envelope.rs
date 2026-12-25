//! Shared wire/envelope codecs for Tsukuyomi offscreen wrappers.

use crate::{ErrorKind, OffscreenError};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const MAX_FONTS: usize = 64;

pub fn encode_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX_LOWER[(b >> 4) as usize] as char);
        out.push(HEX_LOWER[(b & 0x0F) as usize] as char);
    }
    out
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn decode_hex(hex: &str) -> Result<Vec<u8>, OffscreenError> {
    let raw = hex.as_bytes();
    if !raw.len().is_multiple_of(2) {
        return Err(OffscreenError::new(
            ErrorKind::InvalidWire,
            "hex payload must have even length",
        ));
    }
    let mut out = Vec::with_capacity(raw.len() / 2);
    let mut i = 0;
    while i < raw.len() {
        let hi = hex_nibble(raw[i]).ok_or_else(|| {
            OffscreenError::new(ErrorKind::InvalidWire, format!("invalid hex digit at {i}"))
        })?;
        let lo = hex_nibble(raw[i + 1]).ok_or_else(|| {
            OffscreenError::new(
                ErrorKind::InvalidWire,
                format!("invalid hex digit at {}", i + 1),
            )
        })?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

pub fn parse_slots_csv(csv: &str) -> Result<Vec<f64>, OffscreenError> {
    let trimmed = csv.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    if let Some(hex) = trimmed.strip_prefix("f64le:") {
        let bytes = decode_hex(hex)?;
        if !bytes.len().is_multiple_of(8) {
            return Err(OffscreenError::new(
                ErrorKind::InvalidWire,
                "f64le slot payload length must be a multiple of 8",
            ));
        }
        let mut out = Vec::with_capacity(bytes.len() / 8);
        for chunk in bytes.chunks_exact(8) {
            let arr: [u8; 8] = chunk
                .try_into()
                .map_err(|_| OffscreenError::new(ErrorKind::InvalidWire, "invalid f64le chunk"))?;
            let v = f64::from_le_bytes(arr);
            out.push(if v.is_finite() { v } else { 0.0 });
        }
        return Ok(out);
    }
    let mut out = Vec::new();
    for part in trimmed.split(',') {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        let v = p.parse::<f64>().unwrap_or(0.0);
        out.push(if v.is_finite() { v } else { 0.0 });
    }
    Ok(out)
}

pub fn parse_fonts_hex_csv(csv: &str) -> Result<Vec<Vec<u8>>, OffscreenError> {
    let trimmed = csv.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let mut fonts = Vec::new();
    for part in trimmed.split(',') {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        if fonts.len() >= MAX_FONTS {
            return Err(OffscreenError::new(
                ErrorKind::InvalidWire,
                "font count exceeds limit",
            ));
        }
        fonts.push(decode_hex(p)?);
    }
    Ok(fonts)
}

/// Unpack a binary font table (`count:u32 LE, [len:u32 LE, font_bytes[len]]*`).
/// Fails closed on truncation, overflow, excessive count, or trailing bytes.
pub fn unpack_fonts_table(bytes: &[u8]) -> Result<Vec<&[u8]>, OffscreenError> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    if bytes.len() < 4 {
        return Err(OffscreenError::new(
            ErrorKind::InvalidWire,
            "truncated font table header",
        ));
    }
    let count = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if count > MAX_FONTS {
        return Err(OffscreenError::new(
            ErrorKind::InvalidWire,
            "font table count exceeds limit",
        ));
    }
    let mut pos = 4usize;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        if bytes.len() - pos < 4 {
            return Err(OffscreenError::new(
                ErrorKind::InvalidWire,
                "truncated font length in font table",
            ));
        }
        let len = u32::from_le_bytes([
            bytes[pos],
            bytes[pos + 1],
            bytes[pos + 2],
            bytes[pos + 3],
        ]) as usize;
        pos += 4;
        if bytes.len() - pos < len {
            return Err(OffscreenError::new(
                ErrorKind::InvalidWire,
                "truncated font bytes in font table",
            ));
        }
        out.push(&bytes[pos..pos + len]);
        pos += len;
    }
    if pos != bytes.len() {
        return Err(OffscreenError::new(
            ErrorKind::InvalidWire,
            "trailing bytes in font table",
        ));
    }
    Ok(out)
}

pub fn format_ok_envelope(width: u32, height: u32, bytes: &[u8]) -> String {
    let mut out = format!("OK:{width}:{height}:");
    out.push_str(&encode_hex(bytes));
    out
}

pub fn format_err_envelope(message: &str) -> String {
    format!("ERR:{message}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_slots_and_font_table_roundtrip() {
        let bytes = [0x00, 0x0A, 0xFF, 0x54];
        let hex = encode_hex(&bytes);
        assert_eq!(hex, "000aff54");
        assert_eq!(decode_hex(&hex).expect("decode"), bytes);
        assert!(decode_hex("abc").is_err());

        let mut f64_hex = String::from("f64le:");
        for v in [1.5f64, -2.25f64, f64::NAN] {
            f64_hex.push_str(&encode_hex(&v.to_le_bytes()));
        }
        let slots = parse_slots_csv(&f64_hex).expect("slots");
        assert_eq!(slots, vec![1.5, -2.25, 0.0]);
        assert_eq!(parse_slots_csv("3.0, 4.5").expect("csv"), vec![3.0, 4.5]);

        let mut table = Vec::new();
        table.extend_from_slice(&2u32.to_le_bytes());
        table.extend_from_slice(&3u32.to_le_bytes());
        table.extend_from_slice(&[1, 2, 3]);
        table.extend_from_slice(&2u32.to_le_bytes());
        table.extend_from_slice(&[4, 5]);
        assert_eq!(
            unpack_fonts_table(&table).expect("table"),
            vec![&[1u8, 2, 3][..], &[4u8, 5][..]]
        );
        table.push(99);
        assert!(unpack_fonts_table(&table).is_err());
    }
}
