//! Thin `wit-bindgen` WebAssembly Component wrapper over `tky-offscreen-core`.
//! Strictly zero imports and zero duplicated rendering/codec logic.

#[cfg(any(target_arch = "wasm32", test))]
const MAX_FONTS: usize = 64;

#[cfg(any(target_arch = "wasm32", test))]
fn validate_font_count(count: usize) -> Result<(), &'static str> {
    if count > MAX_FONTS {
        return Err("font count exceeds limit");
    }
    Ok(())
}

pub fn core_version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

#[cfg(target_arch = "wasm32")]
mod wit_export {
    use tky_offscreen_core::{
        ErrorKind as CoreErrorKind, ImageFormatKind, OffscreenError, RgbaImage as CoreRgba,
        canvas, codec, svg,
    };

    wit_bindgen::generate!({
        path: "../../ui_media/image.wit",
        world: "image-provider",
    });

    use exports::tsukuyomi::image::canvas::Guest as CanvasGuest;
    use exports::tsukuyomi::image::codec::Guest as CodecGuest;
    use exports::tsukuyomi::image::resize::Guest as ResizeGuest;
    use exports::tsukuyomi::image::svg::Guest as SvgGuest;
    use exports::tsukuyomi::image::types::{ErrorKind, ImageError, ImageFormat, RgbaImage};

    fn map_format(fmt: ImageFormat) -> ImageFormatKind {
        match fmt {
            ImageFormat::Png => ImageFormatKind::Png,
            ImageFormat::Jpeg => ImageFormatKind::Jpeg,
            ImageFormat::Webp => ImageFormatKind::WebP,
            ImageFormat::Gif => ImageFormatKind::Gif,
            ImageFormat::Bmp => ImageFormatKind::Bmp,
            ImageFormat::Ico => ImageFormatKind::Ico,
        }
    }

    fn map_error(err: OffscreenError) -> ImageError {
        let kind = match err.kind() {
            CoreErrorKind::InvalidDimensions => ErrorKind::InvalidDimensions,
            CoreErrorKind::PixelBudgetExceeded => ErrorKind::PixelBudgetExceeded,
            CoreErrorKind::InvalidBufferLength => ErrorKind::InvalidBufferLength,
            CoreErrorKind::UnsupportedFormat => ErrorKind::UnsupportedFormat,
            CoreErrorKind::DecodeFailed => ErrorKind::DecodeFailed,
            CoreErrorKind::EncodeFailed => ErrorKind::EncodeFailed,
            CoreErrorKind::ResizeFailed => ErrorKind::ResizeFailed,
            CoreErrorKind::SvgParseFailed => ErrorKind::SvgParseFailed,
            CoreErrorKind::RenderFailed => ErrorKind::RenderFailed,
            CoreErrorKind::InvalidWire => ErrorKind::InvalidWire,
        };
        ImageError {
            kind,
            message: err.message().to_string(),
        }
    }

    fn to_domain_rgba(img: RgbaImage) -> Result<CoreRgba, ImageError> {
        CoreRgba::new(img.width, img.height, img.pixels).map_err(map_error)
    }

    fn from_domain_rgba(img: CoreRgba) -> RgbaImage {
        let (width, height, pixels) = img.into_parts();
        RgbaImage {
            width,
            height,
            pixels,
        }
    }

    struct Component;

    impl CodecGuest for Component {
        fn decode(input: Vec<u8>) -> Result<RgbaImage, ImageError> {
            codec::decode(&input).map(from_domain_rgba).map_err(map_error)
        }

        fn encode(img: RgbaImage, format: ImageFormat) -> Result<Vec<u8>, ImageError> {
            let domain = to_domain_rgba(img)?;
            codec::encode(&domain, map_format(format)).map_err(map_error)
        }
    }

    impl ResizeGuest for Component {
        fn resize_rgba(
            img: RgbaImage,
            dst_width: u32,
            dst_height: u32,
        ) -> Result<RgbaImage, ImageError> {
            let domain = to_domain_rgba(img)?;
            codec::resize_rgba(&domain, dst_width, dst_height)
                .map(from_domain_rgba)
                .map_err(map_error)
        }

        fn resize_icon_png(
            input: Vec<u8>,
            dst_width: u32,
            dst_height: u32,
        ) -> Result<Vec<u8>, ImageError> {
            codec::resize_icon_png(&input, dst_width, dst_height).map_err(map_error)
        }
    }

    impl SvgGuest for Component {
        fn render_svg_rgba(
            svg_markup: String,
            width: u32,
            height: u32,
            fonts: Vec<Vec<u8>>,
        ) -> Result<RgbaImage, ImageError> {
            super::validate_font_count(fonts.len()).map_err(|msg| ImageError {
                kind: ErrorKind::InvalidWire,
                message: msg.to_string(),
            })?;
            let refs: Vec<&[u8]> = fonts.iter().map(Vec::as_slice).collect();
            svg::render_svg_rgba(&svg_markup, width, height, &refs)
                .map(from_domain_rgba)
                .map_err(map_error)
        }

        fn render_svg_png(
            svg_markup: String,
            width: u32,
            height: u32,
            fonts: Vec<Vec<u8>>,
        ) -> Result<Vec<u8>, ImageError> {
            super::validate_font_count(fonts.len()).map_err(|msg| ImageError {
                kind: ErrorKind::InvalidWire,
                message: msg.to_string(),
            })?;
            let refs: Vec<&[u8]> = fonts.iter().map(Vec::as_slice).collect();
            svg::render_svg_png(&svg_markup, width, height, &refs).map_err(map_error)
        }
    }

    impl CanvasGuest for Component {
        fn render_canvas_ops(
            width: u32,
            height: u32,
            scale: f64,
            ops_bytes: Vec<u8>,
            slots: Vec<f64>,
        ) -> Result<RgbaImage, ImageError> {
            canvas::render_canvas_ops_rgba(width, height, scale, &ops_bytes, &slots)
                .map(from_domain_rgba)
                .map_err(map_error)
        }

        fn render_canvas_ops_png(
            width: u32,
            height: u32,
            scale: f64,
            ops_bytes: Vec<u8>,
            slots: Vec<f64>,
        ) -> Result<Vec<u8>, ImageError> {
            canvas::render_canvas_ops_png(width, height, scale, &ops_bytes, &slots)
                .map_err(map_error)
        }
    }

    export!(Component);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_font_count_enforces_max_fonts() {
        assert!(validate_font_count(0).is_ok());
        assert!(validate_font_count(MAX_FONTS).is_ok());
        assert!(validate_font_count(MAX_FONTS + 1).is_err());
    }
}
