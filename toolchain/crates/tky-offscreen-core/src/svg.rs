//! Stateless SVG -> RGBA8 / PNG rendering via `resvg 0.51` (`fontdb` only).
//! Zero OS font lookups, zero filesystem access, caller-supplied font bytes only.

use resvg::tiny_skia::{Pixmap, Transform};
use resvg::usvg::{fontdb, FontdbResolver, ImageHrefResolver, Options, Resolvers, Tree};

use crate::codec::encode_png;
use crate::{Dimensions, ErrorKind, MAX_DIM, OffscreenError, RgbaImage, rgba_from_pixmap};

pub(crate) fn build_font_options(fonts: &[&[u8]]) -> (fontdb::Database, Options) {
    let mut db = fontdb::Database::new();
    for font_bytes in fonts {
        if !font_bytes.is_empty() {
            db.load_font_data(font_bytes.to_vec());
        }
    }

    let mut options = Options::default();
    let first_family = db
        .faces()
        .next()
        .and_then(|face| face.families.first().map(|(name, _)| name.clone()));
    if let Some(first_family) = first_family {
        db.set_serif_family(&first_family);
        db.set_sans_serif_family(&first_family);
        db.set_monospace_family(&first_family);
        db.set_cursive_family(&first_family);
        db.set_fantasy_family(&first_family);
        options.font_family = first_family;
    }

    (db, options)
}

pub(crate) struct CachedFontResolver {
    resolver: FontdbResolver,
    options: Options,
}

impl CachedFontResolver {
    pub(crate) fn new(fonts: &[&[u8]]) -> Self {
        let (db, options) = build_font_options(fonts);
        let resolver = FontdbResolver::new(move || db);
        Self { resolver, options }
    }
}

pub(crate) fn render_svg_rgba_cached(
    svg: &str,
    width: u32,
    height: u32,
    cached: &CachedFontResolver,
) -> Result<RgbaImage, OffscreenError> {
    if svg.trim().is_empty() {
        return Err(OffscreenError::new(
            ErrorKind::SvgParseFailed,
            "SVG input is empty",
        ));
    }
    let dims = Dimensions::new(width, height)?;
    let resolvers = Resolvers {
        image_href: ImageHrefResolver {
            resolve_data: ImageHrefResolver::default_data_resolver(),
            resolve_string: Box::new(|_, _, _| None),
        },
        font: &cached.resolver,
    };
    let tree = Tree::from_str(svg, &cached.options, &resolvers)
        .map_err(|e| OffscreenError::new(ErrorKind::SvgParseFailed, e.to_string()))?;
    let svg_size = tree.size();
    let svg_w = svg_size.width();
    let svg_h = svg_size.height();
    if !svg_w.is_finite() || !svg_h.is_finite() || svg_w <= 0.0 || svg_h <= 0.0 {
        return Err(OffscreenError::new(
            ErrorKind::InvalidDimensions,
            "SVG intrinsic size must be positive and finite",
        ));
    }
    let mut pixmap = Pixmap::new(dims.width(), dims.height())
        .ok_or_else(|| OffscreenError::new(ErrorKind::RenderFailed, "failed to allocate pixmap"))?;
    let sx = dims.width() as f32 / svg_w;
    let sy = dims.height() as f32 / svg_h;
    resvg::render(&tree, Transform::from_scale(sx, sy), &mut pixmap.as_mut());
    rgba_from_pixmap(&pixmap)
}

/// Render sanitized SVG XML at explicit `(width, height)` or intrinsic size `(0, 0)`
/// with finite positive `scale` and caller-supplied font byte slices only.
pub fn render_svg_rgba_scaled(
    svg: &str,
    width: u32,
    height: u32,
    scale: f64,
    fonts: &[&[u8]],
) -> Result<RgbaImage, OffscreenError> {
    if svg.trim().is_empty() {
        return Err(OffscreenError::new(
            ErrorKind::SvgParseFailed,
            "SVG input is empty",
        ));
    }
    if !scale.is_finite() || scale <= 0.0 {
        return Err(OffscreenError::new(
            ErrorKind::InvalidDimensions,
            "scale must be finite and positive",
        ));
    }
    let explicit_dims = match (width, height) {
        (0, 0) => None,
        (0, _) | (_, 0) => {
            return Err(OffscreenError::new(
                ErrorKind::InvalidDimensions,
                "width and height must both be zero (intrinsic) or both within 1..=8192",
            ));
        }
        (w, h) => Some(Dimensions::from_scaled(w, h, scale)?),
    };

    let (db, options) = build_font_options(fonts);
    let resolver = FontdbResolver::new(move || db);
    let resolvers = Resolvers {
        image_href: ImageHrefResolver {
            resolve_data: ImageHrefResolver::default_data_resolver(),
            resolve_string: Box::new(|_, _, _| None),
        },
        font: &resolver,
    };

    let tree = Tree::from_str(svg, &options, &resolvers)
        .map_err(|e| OffscreenError::new(ErrorKind::SvgParseFailed, e.to_string()))?;

    let svg_size = tree.size();
    let svg_w = svg_size.width();
    let svg_h = svg_size.height();
    if !svg_w.is_finite() || !svg_h.is_finite() || svg_w <= 0.0 || svg_h <= 0.0 {
        return Err(OffscreenError::new(
            ErrorKind::InvalidDimensions,
            "SVG intrinsic size must be positive and finite",
        ));
    }

    let dims = match explicit_dims {
        Some(d) => d,
        None => {
            let iw = (f64::from(svg_w) * scale).ceil();
            let ih = (f64::from(svg_h) * scale).ceil();
            if !iw.is_finite()
                || !ih.is_finite()
                || iw < 1.0
                || ih < 1.0
                || iw > f64::from(MAX_DIM)
                || ih > f64::from(MAX_DIM)
            {
                return Err(OffscreenError::new(
                    ErrorKind::InvalidDimensions,
                    "SVG intrinsic dimensions exceed 8192",
                ));
            }
            Dimensions::new(iw as u32, ih as u32)?
        }
    };

    let mut pixmap = Pixmap::new(dims.width(), dims.height())
        .ok_or_else(|| OffscreenError::new(ErrorKind::RenderFailed, "failed to allocate pixmap"))?;

    let sx = dims.width() as f32 / svg_w;
    let sy = dims.height() as f32 / svg_h;
    resvg::render(&tree, Transform::from_scale(sx, sy), &mut pixmap.as_mut());

    rgba_from_pixmap(&pixmap)
}

pub fn render_svg_png_scaled(
    svg: &str,
    width: u32,
    height: u32,
    scale: f64,
    fonts: &[&[u8]],
) -> Result<Vec<u8>, OffscreenError> {
    let rgba = render_svg_rgba_scaled(svg, width, height, scale, fonts)?;
    encode_png(rgba.width(), rgba.height(), rgba.pixels())
}

pub fn render_svg_rgba(
    svg: &str,
    width: u32,
    height: u32,
    fonts: &[&[u8]],
) -> Result<RgbaImage, OffscreenError> {
    render_svg_rgba_scaled(svg, width, height, 1.0, fonts)
}

pub fn render_svg_png(
    svg: &str,
    width: u32,
    height: u32,
    fonts: &[&[u8]],
) -> Result<Vec<u8>, OffscreenError> {
    render_svg_png_scaled(svg, width, height, 1.0, fonts)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::decode;
    use crate::test_util::build_minimal_test_ttf;

    fn px(img: &RgbaImage, x: u32, y: u32) -> [u8; 4] {
        let i = ((y * img.width() + x) * 4) as usize;
        [
            img.pixels()[i],
            img.pixels()[i + 1],
            img.pixels()[i + 2],
            img.pixels()[i + 3],
        ]
    }

    fn count_yellow_pixels(img: &RgbaImage) -> usize {
        img.pixels()
            .chunks_exact(4)
            .filter(|c| c[0] >= 240 && c[1] >= 240 && c[2] <= 20 && c[3] >= 240)
            .count()
    }

    #[test]
    fn svg_rect_and_caller_font_text_render_without_os_fonts() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="32" viewBox="0 0 64 32">
            <rect x="0" y="0" width="64" height="32" fill="rgb(0,0,255)"/>
            <rect x="2" y="2" width="10" height="10" fill="rgb(255,0,0)" fill-opacity="0.5"/>
            <text x="16" y="24" font-size="16" fill="rgb(255,255,0)">Hi</text>
        </svg>"#;

        let no_font = render_svg_rgba(svg, 64, 32, &[]).expect("no font");
        assert_eq!(px(&no_font, 0, 0), [0, 0, 255, 255]);
        let blended = px(&no_font, 5, 5);
        assert!((126..=129).contains(&blended[0]), "got {blended:?}");
        assert!((126..=129).contains(&blended[2]), "got {blended:?}");
        assert_eq!(count_yellow_pixels(&no_font), 0);

        let font = build_minimal_test_ttf();
        let with_font = render_svg_rgba(svg, 64, 32, &[&font]).expect("with font");
        assert_eq!(px(&with_font, 0, 0), [0, 0, 255, 255]);
        assert!(count_yellow_pixels(&with_font) > 10);

        let scaled_2x = render_svg_rgba_scaled(svg, 64, 32, 2.0, &[&font]).expect("2x");
        assert_eq!((scaled_2x.width(), scaled_2x.height()), (128, 64));
        assert!(count_yellow_pixels(&scaled_2x) > 40);

        let png = render_svg_png(svg, 0, 0, &[&font]).expect("png");
        assert!(png.starts_with(&[137, 80, 78, 71, 13, 10, 26, 10]));
        let decoded = decode(&png).expect("decode png");
        assert_eq!((decoded.width(), decoded.height()), (64, 32));
        assert!(count_yellow_pixels(&decoded) > 10);
    }

    #[test]
    fn svg_rejects_invalid_input_scale_and_budgets() {
        assert_eq!(
            render_svg_rgba("", 16, 16, &[]).expect_err("empty").kind(),
            ErrorKind::SvgParseFailed
        );
        assert_eq!(
            render_svg_rgba("<svg><broken", 16, 16, &[])
                .expect_err("malformed")
                .kind(),
            ErrorKind::SvgParseFailed
        );
        let simple = r#"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"></svg>"#;
        assert_eq!(
            render_svg_rgba(simple, 8, 0, &[])
                .expect_err("mixed dims")
                .kind(),
            ErrorKind::InvalidDimensions
        );
        assert_eq!(
            render_svg_rgba_scaled(simple, 8, 8, 0.0, &[])
                .expect_err("zero scale")
                .kind(),
            ErrorKind::InvalidDimensions
        );
        assert_eq!(
            render_svg_rgba_scaled(simple, 8, 8, f64::NAN, &[])
                .expect_err("nan scale")
                .kind(),
            ErrorKind::InvalidDimensions
        );
        assert_eq!(
            render_svg_rgba(simple, 8192, 8192, &[])
                .expect_err("budget")
                .kind(),
            ErrorKind::PixelBudgetExceeded
        );
    }
}
