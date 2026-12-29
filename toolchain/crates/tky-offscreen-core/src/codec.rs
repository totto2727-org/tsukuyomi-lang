//! Stateless multi-format image decode/encode (`image 0.25`) and
//! premultiplied-alpha Lanczos3 resize (`fast_image_resize 6`).

use std::io::Cursor;

use fast_image_resize::images::{Image, ImageRef};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};
use image::{
    DynamicImage, ImageDecoder, ImageEncoder, ImageFormat, ImageReader, Limits,
    RgbaImage as DynRgba,
};

use crate::{
    Dimensions, ErrorKind, ImageFormatKind, MAX_DIM, OffscreenError, RgbaImage,
    within_pixel_budget,
};

pub fn encode_png(width: u32, height: u32, rgba: &[u8]) -> Result<Vec<u8>, OffscreenError> {
    let dims = Dimensions::new(width, height)?;
    let expected = dims.byte_len()?;
    if rgba.len() != expected {
        return Err(OffscreenError::new(
            ErrorKind::InvalidBufferLength,
            "RGBA pixel buffer length does not match width * height * 4",
        ));
    }
    let mut out = Vec::new();
    image::codecs::png::PngEncoder::new(&mut out)
        .write_image(rgba, width, height, image::ExtendedColorType::Rgba8)
        .map_err(|e| OffscreenError::new(ErrorKind::EncodeFailed, e.to_string()))?;
    Ok(out)
}

const MAX_DECODE_INPUT_BYTES: usize = 32 * 1024 * 1024;
const MAX_DECODE_ALLOC_BYTES: u64 = 32 * 1024 * 1024;

pub fn decode(input: &[u8]) -> Result<RgbaImage, OffscreenError> {
    if input.is_empty() {
        return Err(OffscreenError::new(
            ErrorKind::DecodeFailed,
            "image input is empty",
        ));
    }
    if input.len() > MAX_DECODE_INPUT_BYTES {
        return Err(OffscreenError::new(
            ErrorKind::DecodeFailed,
            "image input exceeds maximum allowed byte size",
        ));
    }
    let mut reader = ImageReader::new(Cursor::new(input))
        .with_guessed_format()
        .map_err(|e| OffscreenError::new(ErrorKind::DecodeFailed, e.to_string()))?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_DIM);
    limits.max_image_height = Some(MAX_DIM);
    limits.max_alloc = Some(MAX_DECODE_ALLOC_BYTES);
    reader.limits(limits);
    let decoder = reader
        .into_decoder()
        .map_err(|e| OffscreenError::new(ErrorKind::DecodeFailed, e.to_string()))?;
    let (w, h) = ImageDecoder::dimensions(&decoder);
    let _dims = Dimensions::new(w, h)?;
    let raw = DynamicImage::from_decoder(decoder)
        .map_err(|e| OffscreenError::new(ErrorKind::DecodeFailed, e.to_string()))?
        .into_rgba8()
        .into_raw();
    RgbaImage::new(w, h, raw)
}

pub fn encode(img: &RgbaImage, format: ImageFormatKind) -> Result<Vec<u8>, OffscreenError> {
    if format == ImageFormatKind::Png {
        return encode_png(img.width(), img.height(), img.pixels());
    }
    let rgba_buf = DynRgba::from_raw(img.width(), img.height(), img.pixels().to_vec())
        .ok_or_else(|| {
            OffscreenError::new(ErrorKind::InvalidBufferLength, "invalid RGBA buffer")
        })?;
    let dyn_img = match format {
        ImageFormatKind::Png => {
            return encode_png(img.width(), img.height(), img.pixels());
        }
        ImageFormatKind::Jpeg => {
            DynamicImage::ImageRgb8(DynamicImage::ImageRgba8(rgba_buf).into_rgb8())
        }
        ImageFormatKind::WebP
        | ImageFormatKind::Gif
        | ImageFormatKind::Bmp
        | ImageFormatKind::Ico => DynamicImage::ImageRgba8(rgba_buf),
    };
    let img_fmt = match format {
        ImageFormatKind::Png => ImageFormat::Png,
        ImageFormatKind::Jpeg => ImageFormat::Jpeg,
        ImageFormatKind::WebP => ImageFormat::WebP,
        ImageFormatKind::Gif => ImageFormat::Gif,
        ImageFormatKind::Bmp => ImageFormat::Bmp,
        ImageFormatKind::Ico => ImageFormat::Ico,
    };
    let mut out = Cursor::new(Vec::new());
    dyn_img
        .write_to(&mut out, img_fmt)
        .map_err(|e| OffscreenError::new(ErrorKind::EncodeFailed, e.to_string()))?;
    Ok(out.into_inner())
}

pub fn resize_rgba(
    img: &RgbaImage,
    dst_width: u32,
    dst_height: u32,
) -> Result<RgbaImage, OffscreenError> {
    let dst = Dimensions::new(dst_width, dst_height)?;
    let sw = img.width();
    let sh = img.height();
    let dw = dst.width();
    let dh = dst.height();
    if !within_pixel_budget(dw, sh) || !within_pixel_budget(sw, dh) {
        return Err(OffscreenError::new(
            ErrorKind::PixelBudgetExceeded,
            "intermediate resize buffer exceeds 4,194,304 pixel limit",
        ));
    }
    let src = ImageRef::new(sw, sh, img.pixels(), PixelType::U8x4)
        .map_err(|e| OffscreenError::new(ErrorKind::ResizeFailed, e.to_string()))?;
    let mut out = Image::new(dw, dh, PixelType::U8x4);
    let opts = ResizeOptions::new()
        .resize_alg(ResizeAlg::Convolution(FilterType::Lanczos3))
        .use_alpha(true);
    Resizer::new()
        .resize(&src, &mut out, &opts)
        .map_err(|e| OffscreenError::new(ErrorKind::ResizeFailed, e.to_string()))?;
    RgbaImage::new(dw, dh, out.into_vec())
}

pub fn resize_icon_png(
    input: &[u8],
    dst_width: u32,
    dst_height: u32,
) -> Result<Vec<u8>, OffscreenError> {
    let _dst = Dimensions::new(dst_width, dst_height)?;
    let decoded = decode(input)?;
    let resized = resize_rgba(&decoded, dst_width, dst_height)?;
    encode_png(resized.width(), resized.height(), resized.pixels())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_six_codecs_roundtrip() {
        let mut pixels = Vec::with_capacity(16 * 16 * 4);
        for _ in 0..(16 * 16) {
            pixels.extend_from_slice(&[0, 0, 255, 255]);
        }
        let img = RgbaImage::new(16, 16, pixels).expect("valid image");
        for fmt in [
            ImageFormatKind::Png,
            ImageFormatKind::Jpeg,
            ImageFormatKind::WebP,
            ImageFormatKind::Gif,
            ImageFormatKind::Bmp,
            ImageFormatKind::Ico,
        ] {
            let encoded = encode(&img, fmt).expect("encode");
            let decoded = decode(&encoded).expect("decode");
            assert_eq!(decoded.width(), 16);
            assert_eq!(decoded.height(), 16);
        }
        assert!(decode(b"invalid").is_err());
        assert!(decode(&[]).is_err());
    }

    #[test]
    fn lanczos3_premultiplied_resize_avoids_dark_fringe_and_enforces_budget() {
        let size = 64u32;
        let mut pixels = vec![0u8; (size * size * 4) as usize];
        for y in 0..size {
            for x in 0..size {
                let dx = x as f32 - 31.5;
                let dy = y as f32 - 31.5;
                if dx * dx + dy * dy <= 24.0 * 24.0 {
                    let i = ((y * size + x) * 4) as usize;
                    pixels[i..i + 4].copy_from_slice(&[255, 255, 255, 255]);
                }
            }
        }
        let src = RgbaImage::new(size, size, pixels).expect("valid disc");
        let resized = resize_rgba(&src, 16, 16).expect("resize");
        let mut edge_hits = 0usize;
        for c in resized.pixels().chunks_exact(4) {
            if c[3] > 8 && c[3] < 247 {
                edge_hits += 1;
                assert!(c[0] >= 250 && c[1] >= 250 && c[2] >= 250, "fringe: {c:?}");
            }
        }
        assert!(edge_hits > 0);

        let src_png = encode(&src, ImageFormatKind::Png).expect("encode png");
        let icon_png = resize_icon_png(&src_png, 16, 16).expect("icon resize");
        let icon_dec = decode(&icon_png).expect("decode icon");
        assert_eq!(icon_dec.width(), 16);
        assert_eq!(icon_dec.height(), 16);

        assert_eq!(
            resize_rgba(&src, 8192, 8192).expect_err("budget").kind(),
            ErrorKind::PixelBudgetExceeded
        );
        let tall = RgbaImage::new(1, 8192, vec![0; 8192 * 4]).expect("tall");
        assert_eq!(
            resize_rgba(&tall, 8192, 1).expect_err("intermediate").kind(),
            ErrorKind::PixelBudgetExceeded
        );
    }
}
