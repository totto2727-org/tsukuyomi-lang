//! Stateless `TCNV v1` `CanvasOp` display-list decoder and `resvg::tiny_skia` player.
//! Strictly follows `canvas-wire-spec.md` with fail-closed validation.

use core::f32::consts::{FRAC_PI_2, PI, TAU};
use std::rc::Rc;

use resvg::tiny_skia::{
    BlendMode, Color, FillRule, GradientStop, LineCap, LineJoin, LinearGradient, Mask, Paint, Path,
    PathBuilder, Pixmap, Point, RadialGradient, Rect, Shader, SpreadMode, Stroke, StrokeDash,
    Transform,
};

use crate::codec::encode_png;
use crate::svg::{CachedFontResolver, render_svg_rgba_cached};
use crate::{Dimensions, ErrorKind, OffscreenError, RgbaImage, rgba_from_pixmap};

const TCNV_MAGIC: &[u8; 4] = b"TCNV";
const TCNV_VERSION: u16 = 1;
const MAX_OPS: u32 = 1_000_000;
const MAX_STOPS: u16 = 256;
const MAX_DASH: u16 = 256;
const MAX_STR_BYTES: u32 = 1_048_576;
const MAX_FONT_FAMILY_BYTES: usize = 1_024;
const MAX_SAVE_DEPTH: usize = 256;
const MAX_SHADOW_BLUR_PX: f32 = 64.0;
const MAX_CLIP_MASK_ALLOCS: usize = 16;
const MAX_CLIP_MASK_BYTES: usize = 16 * 1024 * 1024;
const MAX_PATH_CMDS: usize = 16_384;
const MAX_RASTERIZED_PATH_CMDS: usize = 200_000;
const MAX_SHADOW_DRAWS: usize = 64;
const MAX_SHADOW_BLUR_PIXELS: usize = 32 * 1024 * 1024;
const MAX_TEXT_DRAWS: usize = 256;
const MAX_TEXT_BYTES_PER_DRAW: usize = 4_096;
const MAX_TOTAL_TEXT_BYTES: usize = 65_536;

#[derive(Debug, Clone, Copy)]
struct Rgba {
    r: u8,
    g: u8,
    b: u8,
    a: u8,
}

impl Rgba {
    fn to_color(self, global_alpha: f32) -> Color {
        let a = ((f32::from(self.a) / 255.0) * global_alpha).clamp(0.0, 1.0);
        Color::from_rgba(
            f32::from(self.r) / 255.0,
            f32::from(self.g) / 255.0,
            f32::from(self.b) / 255.0,
            a,
        )
        .unwrap_or(Color::TRANSPARENT)
    }

    fn to_svg_rgb(self) -> String {
        format!("rgb({},{},{})", self.r, self.g, self.b)
    }
}

#[derive(Debug, Clone)]
struct Stop {
    offset: f32,
    color: Rgba,
}

#[derive(Debug, Clone)]
enum PaintStyle {
    Solid(Rgba),
    Linear {
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        stops: Rc<[Stop]>,
    },
    Radial {
        x0: f32,
        y0: f32,
        r0: f32,
        x1: f32,
        y1: f32,
        r1: f32,
        stops: Rc<[Stop]>,
    },
}

#[derive(Debug, Clone, Copy)]
struct ShadowState {
    color: Rgba,
    blur: f32,
    offset_x: f32,
    offset_y: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TextAlign {
    Left,
    Center,
    Right,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TextBaseline {
    Alphabetic,
    Top,
    Middle,
    Bottom,
}

#[derive(Debug, Clone)]
struct DrawState {
    user_transform: Transform,
    global_alpha: f32,
    shadow: Option<ShadowState>,
    fill_style: PaintStyle,
    stroke_style: PaintStyle,
    line_width: f32,
    line_cap: LineCap,
    line_join: LineJoin,
    miter_limit: f32,
    line_dash: Rc<[f32]>,
    line_dash_offset: f32,
    font_family: Rc<str>,
    font_size: f32,
    font_weight: u16,
    text_align: TextAlign,
    text_baseline: TextBaseline,
    clip_mask: Option<Rc<Mask>>,
}

impl Default for DrawState {
    fn default() -> Self {
        Self {
            user_transform: Transform::identity(),
            global_alpha: 1.0,
            shadow: None,
            fill_style: PaintStyle::Solid(Rgba {
                r: 0,
                g: 0,
                b: 0,
                a: 255,
            }),
            stroke_style: PaintStyle::Solid(Rgba {
                r: 0,
                g: 0,
                b: 0,
                a: 255,
            }),
            line_width: 1.0,
            line_cap: LineCap::Butt,
            line_join: LineJoin::Miter,
            miter_limit: 10.0,
            line_dash: Rc::from([]),
            line_dash_offset: 0.0,
            font_family: Rc::from("sans-serif"),
            font_size: 14.0,
            font_weight: 400,
            text_align: TextAlign::Left,
            text_baseline: TextBaseline::Alphabetic,
            clip_mask: None,
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum PathCmd {
    MoveTo(f32, f32),
    LineTo(f32, f32),
    QuadTo(f32, f32, f32, f32),
    CubicTo(f32, f32, f32, f32, f32, f32),
    Close,
}

#[derive(Debug, Default, Clone)]
struct CanvasPath {
    cmds: Vec<PathCmd>,
    current: Option<(f32, f32)>,
    subpath_start: Option<(f32, f32)>,
}

impl CanvasPath {
    fn clear(&mut self) {
        self.cmds.clear();
        self.current = None;
        self.subpath_start = None;
    }

    fn push_cmd(&mut self, cmd: PathCmd) -> Result<(), OffscreenError> {
        if self.cmds.len() >= MAX_PATH_CMDS {
            return Err(OffscreenError::new(
                ErrorKind::InvalidWire,
                format!("TCNV path command count exceeds {MAX_PATH_CMDS}"),
            ));
        }
        self.cmds.push(cmd);
        Ok(())
    }

    fn move_to(&mut self, x: f32, y: f32) -> Result<(), OffscreenError> {
        self.push_cmd(PathCmd::MoveTo(x, y))?;
        self.current = Some((x, y));
        self.subpath_start = Some((x, y));
        Ok(())
    }

    fn line_to(&mut self, x: f32, y: f32) -> Result<(), OffscreenError> {
        if self.current.is_none() {
            return self.move_to(x, y);
        }
        self.push_cmd(PathCmd::LineTo(x, y))?;
        self.current = Some((x, y));
        Ok(())
    }

    fn quad_to(&mut self, cpx: f32, cpy: f32, x: f32, y: f32) -> Result<(), OffscreenError> {
        if self.current.is_none() {
            self.move_to(cpx, cpy)?;
        }
        self.push_cmd(PathCmd::QuadTo(cpx, cpy, x, y))?;
        self.current = Some((x, y));
        Ok(())
    }

    fn cubic_to(
        &mut self,
        cp1x: f32,
        cp1y: f32,
        cp2x: f32,
        cp2y: f32,
        x: f32,
        y: f32,
    ) -> Result<(), OffscreenError> {
        if self.current.is_none() {
            self.move_to(cp1x, cp1y)?;
        }
        self.push_cmd(PathCmd::CubicTo(cp1x, cp1y, cp2x, cp2y, x, y))?;
        self.current = Some((x, y));
        Ok(())
    }

    fn close(&mut self) -> Result<(), OffscreenError> {
        if let Some(start) = self.subpath_start {
            self.push_cmd(PathCmd::Close)?;
            self.current = Some(start);
        }
        Ok(())
    }

    fn rect(&mut self, x: f32, y: f32, w: f32, h: f32) -> Result<(), OffscreenError> {
        self.move_to(x, y)?;
        self.line_to(x + w, y)?;
        self.line_to(x + w, y + h)?;
        self.line_to(x, y + h)?;
        self.close()
    }

    fn round_rect(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
    ) -> Result<(), OffscreenError> {
        let r = radius.max(0.0).min(w.abs() * 0.5).min(h.abs() * 0.5);
        if r <= 0.0 {
            return self.rect(x, y, w, h);
        }
        let (x0, x1) = if w >= 0.0 { (x, x + w) } else { (x + w, x) };
        let (y0, y1) = if h >= 0.0 { (y, y + h) } else { (y + h, y) };
        // Magic cubic Bezier factor for a quarter-circle arc: 4/3 * tan(pi/8).
        let k = 0.552_284_8 * r;
        self.move_to(x0 + r, y0)?;
        self.line_to(x1 - r, y0)?;
        self.cubic_to(x1 - r + k, y0, x1, y0 + r - k, x1, y0 + r)?;
        self.line_to(x1, y1 - r)?;
        self.cubic_to(x1, y1 - r + k, x1 - r + k, y1, x1 - r, y1)?;
        self.line_to(x0 + r, y1)?;
        self.cubic_to(x0 + r - k, y1, x0, y1 - r + k, x0, y1 - r)?;
        self.line_to(x0, y0 + r)?;
        self.cubic_to(x0, y0 + r - k, x0 + r - k, y0, x0 + r, y0)?;
        self.close()
    }

    fn arc(
        &mut self,
        cx: f32,
        cy: f32,
        r: f32,
        start_angle: f32,
        end_angle: f32,
        ccw: bool,
    ) -> Result<(), OffscreenError> {
        let radius = r.max(0.0);
        if !cx.is_finite()
            || !cy.is_finite()
            || !radius.is_finite()
            || !start_angle.is_finite()
            || !end_angle.is_finite()
        {
            return Ok(());
        }
        let mut sweep = end_angle - start_angle;
        if ccw {
            if sweep <= -TAU {
                sweep = -TAU;
            } else if sweep > 0.0 {
                sweep = (sweep % TAU) - TAU;
            } else {
                sweep %= TAU;
                if sweep == 0.0 && end_angle < start_angle {
                    sweep = -TAU;
                }
            }
        } else if sweep >= TAU {
            sweep = TAU;
        } else if sweep < 0.0 {
            sweep = (sweep % TAU) + TAU;
        } else {
            sweep %= TAU;
            if sweep == 0.0 && end_angle > start_angle {
                sweep = TAU;
            }
        }

        let sx = cx + radius * start_angle.cos();
        let sy = cy + radius * start_angle.sin();
        if self.current.is_none() {
            self.move_to(sx, sy)?;
        } else {
            self.line_to(sx, sy)?;
        }
        if radius == 0.0 || sweep.abs() < 1e-6 {
            return Ok(());
        }

        let segments = (sweep.abs() / FRAC_PI_2).ceil().clamp(1.0, 4.0) as usize;
        let step = sweep / segments as f32;
        let mut angle = start_angle;
        for _ in 0..segments {
            let next = angle + step;
            let k = (4.0 / 3.0) * (step * 0.25).tan();
            let (s0, c0) = angle.sin_cos();
            let (s1, c1) = next.sin_cos();
            let p0x = cx + radius * c0;
            let p0y = cy + radius * s0;
            let p1x = cx + radius * c1;
            let p1y = cy + radius * s1;
            let cp1x = p0x - k * radius * s0;
            let cp1y = p0y + k * radius * c0;
            let cp2x = p1x + k * radius * s1;
            let cp2y = p1y - k * radius * c1;
            self.cubic_to(cp1x, cp1y, cp2x, cp2y, p1x, p1y)?;
            angle = next;
        }
        let _ = PI;
        Ok(())
    }

    fn build(&self) -> Option<Path> {
        let mut pb = PathBuilder::new();
        for &cmd in &self.cmds {
            match cmd {
                PathCmd::MoveTo(x, y) => pb.move_to(x, y),
                PathCmd::LineTo(x, y) => pb.line_to(x, y),
                PathCmd::QuadTo(cpx, cpy, x, y) => pb.quad_to(cpx, cpy, x, y),
                PathCmd::CubicTo(c1x, c1y, c2x, c2y, x, y) => {
                    pb.cubic_to(c1x, c1y, c2x, c2y, x, y)
                }
                PathCmd::Close => pb.close(),
            }
        }
        pb.finish()
    }
}

struct WireReader<'a> {
    bytes: &'a [u8],
    slots: &'a [f64],
    pos: usize,
}

impl<'a> WireReader<'a> {
    fn new(bytes: &'a [u8], slots: &'a [f64]) -> Self {
        Self {
            bytes,
            slots,
            pos: 0,
        }
    }

    fn wire_err(msg: impl Into<String>) -> OffscreenError {
        OffscreenError::new(ErrorKind::InvalidWire, msg)
    }

    fn ensure(&self, n: usize) -> Result<(), OffscreenError> {
        if self.bytes.len().saturating_sub(self.pos) < n {
            return Err(Self::wire_err(format!(
                "truncated TCNV stream at offset {}",
                self.pos
            )));
        }
        Ok(())
    }

    fn u8(&mut self) -> Result<u8, OffscreenError> {
        self.ensure(1)?;
        let v = self.bytes[self.pos];
        self.pos += 1;
        Ok(v)
    }

    fn u16(&mut self) -> Result<u16, OffscreenError> {
        self.ensure(2)?;
        let v = u16::from_le_bytes([self.bytes[self.pos], self.bytes[self.pos + 1]]);
        self.pos += 2;
        Ok(v)
    }

    fn u32(&mut self) -> Result<u32, OffscreenError> {
        self.ensure(4)?;
        let v = u32::from_le_bytes([
            self.bytes[self.pos],
            self.bytes[self.pos + 1],
            self.bytes[self.pos + 2],
            self.bytes[self.pos + 3],
        ]);
        self.pos += 4;
        Ok(v)
    }

    fn f64(&mut self) -> Result<f64, OffscreenError> {
        self.ensure(8)?;
        let b = &self.bytes[self.pos..self.pos + 8];
        let v = f64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
        self.pos += 8;
        Ok(v)
    }

    fn rgba(&mut self) -> Result<Rgba, OffscreenError> {
        self.ensure(4)?;
        let c = Rgba {
            r: self.bytes[self.pos],
            g: self.bytes[self.pos + 1],
            b: self.bytes[self.pos + 2],
            a: self.bytes[self.pos + 3],
        };
        self.pos += 4;
        Ok(c)
    }

    fn num(&mut self) -> Result<f32, OffscreenError> {
        let tag = self.u8()?;
        let val = match tag {
            0 => self.f64()?,
            1 => {
                let idx = self.u32()? as usize;
                self.slots.get(idx).copied().unwrap_or(0.0)
            }
            _ => {
                return Err(Self::wire_err(format!(
                    "invalid CanvasNum tag {tag} at offset {}",
                    self.pos - 1
                )));
            }
        };
        Ok(if val.is_finite() { val as f32 } else { 0.0 })
    }

    fn str(&mut self) -> Result<String, OffscreenError> {
        let len = self.u32()?;
        if len > MAX_STR_BYTES {
            return Err(Self::wire_err(format!(
                "TCNV string length {len} exceeds {MAX_STR_BYTES}"
            )));
        }
        let n = len as usize;
        self.ensure(n)?;
        let slice = &self.bytes[self.pos..self.pos + n];
        self.pos += n;
        core::str::from_utf8(slice)
            .map(String::from)
            .map_err(|_| Self::wire_err("invalid UTF-8 in TCNV string"))
    }

    fn stops(&mut self) -> Result<Rc<[Stop]>, OffscreenError> {
        let count = self.u16()?;
        if count > MAX_STOPS {
            return Err(Self::wire_err(format!(
                "TCNV gradient stop count {count} exceeds {MAX_STOPS}"
            )));
        }
        let mut out = Vec::with_capacity(usize::from(count));
        for _ in 0..count {
            let offset = self.num()?.clamp(0.0, 1.0);
            let color = self.rgba()?;
            out.push(Stop { offset, color });
        }
        Ok(Rc::from(out))
    }

    fn paint(&mut self) -> Result<PaintStyle, OffscreenError> {
        let tag = self.u8()?;
        match tag {
            0 => Ok(PaintStyle::Solid(self.rgba()?)),
            1 => Ok(PaintStyle::Linear {
                x0: self.num()?,
                y0: self.num()?,
                x1: self.num()?,
                y1: self.num()?,
                stops: self.stops()?,
            }),
            2 => Ok(PaintStyle::Radial {
                x0: self.num()?,
                y0: self.num()?,
                r0: self.num()?.max(0.0),
                x1: self.num()?,
                y1: self.num()?,
                r1: self.num()?.max(0.0),
                stops: self.stops()?,
            }),
            _ => Err(Self::wire_err(format!(
                "invalid PaintStyle tag {tag} at offset {}",
                self.pos - 1
            ))),
        }
    }
}

fn build_gradient_stops(stops: &[Stop], global_alpha: f32) -> Vec<GradientStop> {
    let mut sorted: Vec<Stop> = stops.to_vec();
    sorted.sort_by(|a, b| a.offset.total_cmp(&b.offset));
    sorted
        .into_iter()
        .map(|s| GradientStop::new(s.offset.clamp(0.0, 1.0), s.color.to_color(global_alpha)))
        .collect()
}

fn make_paint<'a>(style: &PaintStyle, global_alpha: f32) -> Option<Paint<'a>> {
    let shader = match style {
        PaintStyle::Solid(c) => Shader::SolidColor(c.to_color(global_alpha)),
        PaintStyle::Linear {
            x0,
            y0,
            x1,
            y1,
            stops,
        } => {
            let gs = build_gradient_stops(stops, global_alpha);
            // tiny_skia transforms paint.shader by the draw transform automatically.
            LinearGradient::new(
                Point::from_xy(*x0, *y0),
                Point::from_xy(*x1, *y1),
                gs,
                SpreadMode::Pad,
                Transform::identity(),
            )?
        }
        PaintStyle::Radial {
            x0,
            y0,
            r0,
            x1,
            y1,
            r1,
            stops,
        } => {
            let gs = build_gradient_stops(stops, global_alpha);
            RadialGradient::new(
                Point::from_xy(*x0, *y0),
                *r0,
                Point::from_xy(*x1, *y1),
                *r1,
                gs,
                SpreadMode::Pad,
                Transform::identity(),
            )?
        }
    };
    Some(Paint {
        shader,
        blend_mode: BlendMode::SourceOver,
        anti_alias: true,
        force_hq_pipeline: false,
        colorspace: resvg::tiny_skia::ColorSpace::SimpleSRGB,
    })
}

fn make_stroke(state: &DrawState) -> Stroke {
    let dash = if state.line_dash.is_empty() {
        None
    } else {
        let mut segs = state.line_dash.to_vec();
        if !segs.len().is_multiple_of(2) {
            segs.extend_from_within(..);
        }
        StrokeDash::new(segs, state.line_dash_offset)
    };
    Stroke {
        width: state.line_width.max(0.0),
        miter_limit: state.miter_limit.max(1.0),
        line_cap: state.line_cap,
        line_join: state.line_join,
        dash,
    }
}

fn box_blur_alpha_pass(src: &[u8], dst: &mut [u8], w: usize, h: usize, radius: usize, horiz: bool) {
    if radius == 0 || w == 0 || h == 0 {
        dst.copy_from_slice(src);
        return;
    }
    let window = (radius * 2 + 1) as u32;
    if horiz {
        for y in 0..h {
            let row = y * w;
            let mut sum = 0u32;
            for dx in -(radius as isize)..=(radius as isize) {
                let x = dx.clamp(0, (w - 1) as isize) as usize;
                sum += u32::from(src[row + x]);
            }
            for x in 0..w {
                dst[row + x] = (sum / window) as u8;
                let rm = (x as isize - radius as isize).clamp(0, (w - 1) as isize) as usize;
                let add = (x as isize + radius as isize + 1).clamp(0, (w - 1) as isize) as usize;
                sum = sum + u32::from(src[row + add]) - u32::from(src[row + rm]);
            }
        }
    } else {
        for x in 0..w {
            let mut sum = 0u32;
            for dy in -(radius as isize)..=(radius as isize) {
                let y = dy.clamp(0, (h - 1) as isize) as usize;
                sum += u32::from(src[y * w + x]);
            }
            for y in 0..h {
                dst[y * w + x] = (sum / window) as u8;
                let rm = (y as isize - radius as isize).clamp(0, (h - 1) as isize) as usize;
                let add = (y as isize + radius as isize + 1).clamp(0, (h - 1) as isize) as usize;
                sum = sum + u32::from(src[add * w + x]) - u32::from(src[rm * w + x]);
            }
        }
    }
}

fn draw_shadow_for_shape(
    target: &mut Pixmap,
    state: &DrawState,
    scale: f32,
    draw_mask_shape: impl FnOnce(&mut Pixmap),
) {
    let Some(shadow) = state.shadow else {
        return;
    };
    let shadow_color = shadow.color.to_color(state.global_alpha);
    if shadow_color.alpha() <= 0.0 {
        return;
    }
    let w = target.width();
    let h = target.height();
    let Some(mut scratch) = Pixmap::new(w, h) else {
        return;
    };
    draw_mask_shape(&mut scratch);

    let alpha_len = (w as usize) * (h as usize);
    let mut alpha_a: Vec<u8> = scratch.pixels().iter().map(|p| p.alpha()).collect();
    let radius = (shadow.blur.max(0.0) * scale * 0.5)
        .round()
        .clamp(0.0, MAX_SHADOW_BLUR_PX) as usize;
    if radius > 0 {
        let mut alpha_b = vec![0u8; alpha_len];
        for _ in 0..3 {
            box_blur_alpha_pass(&alpha_a, &mut alpha_b, w as usize, h as usize, radius, true);
            box_blur_alpha_pass(&alpha_b, &mut alpha_a, w as usize, h as usize, radius, false);
        }
    }

    let ox = (shadow.offset_x * scale).round() as isize;
    let oy = (shadow.offset_y * scale).round() as isize;
    let sr = f32::from(shadow.color.r) / 255.0;
    let sg = f32::from(shadow.color.g) / 255.0;
    let sb = f32::from(shadow.color.b) / 255.0;
    let sa_mul = (f32::from(shadow.color.a) / 255.0) * state.global_alpha;
    let Some(mut shadow_pm) = Pixmap::new(w, h) else {
        return;
    };
    let spx = shadow_pm.pixels_mut();
    for y in 0..h as isize {
        let sy = y - oy;
        if sy < 0 || sy >= h as isize {
            continue;
        }
        for x in 0..w as isize {
            let sx = x - ox;
            if sx < 0 || sx >= w as isize {
                continue;
            }
            let mask_a = f32::from(alpha_a[sy as usize * w as usize + sx as usize]) / 255.0;
            let a = (mask_a * sa_mul).clamp(0.0, 1.0);
            if a > 0.0 {
                let c = Color::from_rgba(sr, sg, sb, a).unwrap_or(Color::TRANSPARENT);
                spx[y as usize * w as usize + x as usize] = c.premultiply().to_color_u8();
            }
        }
    }

    let pp = resvg::tiny_skia::PixmapPaint {
        opacity: 1.0,
        blend_mode: BlendMode::SourceOver,
        quality: resvg::tiny_skia::FilterQuality::Nearest,
    };
    target.draw_pixmap(
        0,
        0,
        shadow_pm.as_ref(),
        &pp,
        Transform::identity(),
        state.clip_mask.as_deref(),
    );
}

fn escape_xml(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

struct TextDrawParams<'a> {
    text: &'a str,
    x: f32,
    y: f32,
    stroke: bool,
    scale: f32,
    cached_fonts: &'a CachedFontResolver,
}

fn draw_canvas_text(target: &mut Pixmap, state: &DrawState, params: TextDrawParams<'_>) {
    let TextDrawParams {
        text,
        x,
        y,
        stroke,
        scale,
        cached_fonts,
    } = params;
    if text.is_empty() {
        return;
    }
    let style = if stroke {
        &state.stroke_style
    } else {
        &state.fill_style
    };
    let color = match style {
        PaintStyle::Solid(c) => *c,
        PaintStyle::Linear { stops, .. } | PaintStyle::Radial { stops, .. } => stops
            .first()
            .map(|s| s.color)
            .unwrap_or(Rgba {
                r: 0,
                g: 0,
                b: 0,
                a: 255,
            }),
    };
    let alpha = ((f32::from(color.a) / 255.0) * state.global_alpha).clamp(0.0, 1.0);
    let anchor = match state.text_align {
        TextAlign::Left => "start",
        TextAlign::Center => "middle",
        TextAlign::Right => "end",
    };
    let baseline = match state.text_baseline {
        TextBaseline::Alphabetic => "alphabetic",
        TextBaseline::Top => "text-before-edge",
        TextBaseline::Middle => "central",
        TextBaseline::Bottom => "text-after-edge",
    };
    let t = Transform::from_scale(scale, scale).pre_concat(state.user_transform);
    let paint_attrs = if stroke {
        format!(
            r#"fill="none" stroke="{}" stroke-opacity="{alpha}" stroke-width="{}""#,
            color.to_svg_rgb(),
            state.line_width.max(0.5)
        )
    } else {
        format!(
            r#"fill="{}" fill-opacity="{alpha}""#,
            color.to_svg_rgb()
        )
    };
    let svg = format!(
        r#"<svg xmlns="http://www.w3.org/2000/svg" width="{}" height="{}" viewBox="0 0 {} {}"><g transform="matrix({} {} {} {} {} {})"><text x="{x}" y="{y}" font-family="{}" font-size="{}" font-weight="{}" text-anchor="{anchor}" dominant-baseline="{baseline}" {paint_attrs}>{}</text></g></svg>"#,
        target.width(),
        target.height(),
        target.width(),
        target.height(),
        t.sx,
        t.ky,
        t.kx,
        t.sy,
        t.tx,
        t.ty,
        escape_xml(&state.font_family),
        state.font_size.max(1.0),
        state.font_weight,
        escape_xml(text),
    );
    if let Ok(img) = render_svg_rgba_cached(&svg, target.width(), target.height(), cached_fonts)
        && let Some(mut text_pm) = Pixmap::new(img.width(), img.height())
    {
        for (dst, c) in text_pm
            .pixels_mut()
            .iter_mut()
            .zip(img.pixels().chunks_exact(4))
        {
            if let Some(col) = resvg::tiny_skia::ColorU8::from_rgba(c[0], c[1], c[2], c[3])
                .premultiply()
                .into()
            {
                *dst = col;
            }
        }
        let pp = resvg::tiny_skia::PixmapPaint {
            opacity: 1.0,
            blend_mode: BlendMode::SourceOver,
            quality: resvg::tiny_skia::FilterQuality::Nearest,
        };
        target.draw_pixmap(
            0,
            0,
            text_pm.as_ref(),
            &pp,
            Transform::identity(),
            state.clip_mask.as_deref(),
        );
    }
}

fn rect_path(x: f32, y: f32, w: f32, h: f32) -> Option<Path> {
    let mut pb = PathBuilder::new();
    let r = Rect::from_xywh(x, y, w, h)?;
    pb.push_rect(r);
    pb.finish()
}

pub fn render_canvas_ops_rgba_with_fonts(
    width: u32,
    height: u32,
    scale: f64,
    ops_bytes: &[u8],
    slots: &[f64],
    fonts: &[&[u8]],
) -> Result<RgbaImage, OffscreenError> {
    let dims = Dimensions::from_scaled(width, height, scale)?;
    let px_w = dims.width();
    let px_h = dims.height();
    let scale_f32 = scale as f32;
    let base_scale = Transform::from_scale(scale_f32, scale_f32);

    let mut reader = WireReader::new(ops_bytes, slots);
    reader.ensure(12)?;
    if &reader.bytes[0..4] != TCNV_MAGIC {
        return Err(WireReader::wire_err("invalid TCNV magic header"));
    }
    reader.pos = 4;
    let version = reader.u16()?;
    if version != TCNV_VERSION {
        return Err(WireReader::wire_err(format!(
            "unsupported TCNV version {version}"
        )));
    }
    let flags = reader.u16()?;
    if flags != 0 {
        return Err(WireReader::wire_err(format!(
            "non-zero TCNV flags {flags}"
        )));
    }
    let op_count = reader.u32()?;
    if op_count > MAX_OPS {
        return Err(WireReader::wire_err(format!(
            "TCNV op_count {op_count} exceeds {MAX_OPS}"
        )));
    }

    let mut pixmap = Pixmap::new(px_w, px_h)
        .ok_or_else(|| OffscreenError::new(ErrorKind::RenderFailed, "failed to allocate pixmap"))?;
    let mut state = DrawState::default();
    let mut stack: Vec<DrawState> = Vec::new();
    let mut path = CanvasPath::default();
    let mask_bytes_each = (px_w as usize).saturating_mul(px_h as usize);
    let mut clip_mask_allocs: usize = 0;
    let mut clip_mask_bytes: usize = 0;
    let mut rasterized_path_cmds: usize = 0;
    let mut shadow_draws: usize = 0;
    let mut shadow_blur_pixels: usize = 0;
    let mut text_draws: usize = 0;
    let mut total_text_bytes: usize = 0;
    let mut cached_fonts: Option<CachedFontResolver> = None;

    let charge_shadow = |shadow_draws: &mut usize,
                         shadow_blur_pixels: &mut usize,
                         state: &DrawState|
     -> Result<(), OffscreenError> {
        let Some(shadow) = state.shadow else {
            return Ok(());
        };
        if shadow.color.to_color(state.global_alpha).alpha() <= 0.0 {
            return Ok(());
        }
        *shadow_draws = shadow_draws.saturating_add(1);
        if *shadow_draws > MAX_SHADOW_DRAWS {
            return Err(WireReader::wire_err(format!(
                "TCNV shadow draw count exceeds {MAX_SHADOW_DRAWS}"
            )));
        }
        let radius = (shadow.blur.max(0.0) * scale_f32 * 0.5)
            .round()
            .clamp(0.0, MAX_SHADOW_BLUR_PX) as usize;
        let cost = mask_bytes_each.saturating_mul(radius.max(1));
        *shadow_blur_pixels = shadow_blur_pixels.saturating_add(cost);
        if *shadow_blur_pixels > MAX_SHADOW_BLUR_PIXELS {
            return Err(WireReader::wire_err(format!(
                "TCNV shadow blur pixel budget exceeds {MAX_SHADOW_BLUR_PIXELS}"
            )));
        }
        Ok(())
    };
    let charge_path = |rasterized_path_cmds: &mut usize, cmd_len: usize| -> Result<(), OffscreenError> {
        *rasterized_path_cmds = rasterized_path_cmds.saturating_add(cmd_len.max(1));
        if *rasterized_path_cmds > MAX_RASTERIZED_PATH_CMDS {
            return Err(WireReader::wire_err(format!(
                "TCNV rasterized path command budget exceeds {MAX_RASTERIZED_PATH_CMDS}"
            )));
        }
        Ok(())
    };

    for _ in 0..op_count {
        let op = reader.u8()?;
        let effective_ts = base_scale.pre_concat(state.user_transform);
        match op {
            0x01 => {
                if stack.len() >= MAX_SAVE_DEPTH {
                    return Err(WireReader::wire_err("TCNV save stack overflow"));
                }
                stack.push(state.clone());
            }
            0x02 => {
                if let Some(prev) = stack.pop() {
                    state = prev;
                }
            }
            0x03 => {
                let a = reader.num()?;
                let b = reader.num()?;
                let c = reader.num()?;
                let d = reader.num()?;
                let e = reader.num()?;
                let f = reader.num()?;
                let delta = Transform::from_row(a, b, c, d, e, f);
                state.user_transform = state.user_transform.pre_concat(delta);
            }
            0x04 => {
                let a = reader.num()?;
                let b = reader.num()?;
                let c = reader.num()?;
                let d = reader.num()?;
                let e = reader.num()?;
                let f = reader.num()?;
                state.user_transform = Transform::from_row(a, b, c, d, e, f);
            }
            0x05 => {
                state.user_transform = Transform::identity();
            }
            0x06 => {
                state.global_alpha = reader.num()?.clamp(0.0, 1.0);
            }
            0x07 => {
                let color = reader.rgba()?;
                let blur = reader.num()?.max(0.0);
                let offset_x = reader.num()?;
                let offset_y = reader.num()?;
                state.shadow = Some(ShadowState {
                    color,
                    blur,
                    offset_x,
                    offset_y,
                });
            }
            0x08 => {
                state.shadow = None;
            }
            0x09 => {
                state.fill_style = reader.paint()?;
            }
            0x0A => {
                state.stroke_style = reader.paint()?;
            }
            0x0B => {
                state.line_width = reader.num()?.max(0.0);
            }
            0x0C => {
                let raw = reader.u8()?;
                state.line_cap = match raw {
                    0 => LineCap::Butt,
                    1 => LineCap::Round,
                    2 => LineCap::Square,
                    _ => {
                        return Err(WireReader::wire_err(format!("invalid LineCap tag {raw}")));
                    }
                };
            }
            0x0D => {
                let raw = reader.u8()?;
                state.line_join = match raw {
                    0 => LineJoin::Miter,
                    1 => LineJoin::Round,
                    2 => LineJoin::Bevel,
                    _ => {
                        return Err(WireReader::wire_err(format!("invalid LineJoin tag {raw}")));
                    }
                };
            }
            0x0E => {
                state.miter_limit = reader.num()?.max(1.0);
            }
            0x0F => {
                let count = reader.u16()?;
                if count > MAX_DASH {
                    return Err(WireReader::wire_err(format!(
                        "TCNV dash count {count} exceeds {MAX_DASH}"
                    )));
                }
                let mut segs = Vec::with_capacity(usize::from(count));
                for _ in 0..count {
                    segs.push(reader.num()?.max(0.0));
                }
                let offset = reader.num()?;
                state.line_dash = Rc::from(segs);
                state.line_dash_offset = offset;
            }
            0x10 => path.clear(),
            0x11 => {
                let x = reader.num()?;
                let y = reader.num()?;
                path.move_to(x, y)?;
            }
            0x12 => {
                let x = reader.num()?;
                let y = reader.num()?;
                path.line_to(x, y)?;
            }
            0x13 => {
                let cpx = reader.num()?;
                let cpy = reader.num()?;
                let x = reader.num()?;
                let y = reader.num()?;
                path.quad_to(cpx, cpy, x, y)?;
            }
            0x14 => {
                let c1x = reader.num()?;
                let c1y = reader.num()?;
                let c2x = reader.num()?;
                let c2y = reader.num()?;
                let x = reader.num()?;
                let y = reader.num()?;
                path.cubic_to(c1x, c1y, c2x, c2y, x, y)?;
            }
            0x15 => {
                let x = reader.num()?;
                let y = reader.num()?;
                let r = reader.num()?;
                let sa = reader.num()?;
                let ea = reader.num()?;
                let ccw = reader.u8()?;
                if ccw > 1 {
                    return Err(WireReader::wire_err(format!("invalid arc ccw byte {ccw}")));
                }
                path.arc(x, y, r, sa, ea, ccw == 1)?;
            }
            0x16 => {
                let x = reader.num()?;
                let y = reader.num()?;
                let w = reader.num()?;
                let h = reader.num()?;
                path.rect(x, y, w, h)?;
            }
            0x17 => {
                let x = reader.num()?;
                let y = reader.num()?;
                let w = reader.num()?;
                let h = reader.num()?;
                let r = reader.num()?;
                path.round_rect(x, y, w, h, r)?;
            }
            0x18 => path.close()?,
            0x19 => {
                let rule_raw = reader.u8()?;
                let fill_rule = match rule_raw {
                    0 => FillRule::Winding,
                    1 => FillRule::EvenOdd,
                    _ => {
                        return Err(WireReader::wire_err(format!(
                            "invalid FillRule tag {rule_raw}"
                        )));
                    }
                };
                charge_path(&mut rasterized_path_cmds, path.cmds.len())?;
                if let (Some(built), Some(paint)) =
                    (path.build(), make_paint(&state.fill_style, state.global_alpha))
                {
                    if state.shadow.is_some() {
                        charge_shadow(&mut shadow_draws, &mut shadow_blur_pixels, &state)?;
                        draw_shadow_for_shape(&mut pixmap, &state, scale_f32, |scratch| {
                            let mut mp = Paint::default();
                            mp.set_color(Color::BLACK);
                            mp.anti_alias = true;
                            scratch.fill_path(&built, &mp, fill_rule, effective_ts, None);
                        });
                    }
                    pixmap.fill_path(
                        &built,
                        &paint,
                        fill_rule,
                        effective_ts,
                        state.clip_mask.as_deref(),
                    );
                }
            }
            0x1A => {
                charge_path(&mut rasterized_path_cmds, path.cmds.len())?;
                if let (Some(built), Some(paint)) = (
                    path.build(),
                    make_paint(&state.stroke_style, state.global_alpha),
                ) {
                    let stroke = make_stroke(&state);
                    if state.shadow.is_some() {
                        charge_shadow(&mut shadow_draws, &mut shadow_blur_pixels, &state)?;
                        draw_shadow_for_shape(&mut pixmap, &state, scale_f32, |scratch| {
                            let mut mp = Paint::default();
                            mp.set_color(Color::BLACK);
                            mp.anti_alias = true;
                            scratch.stroke_path(&built, &mp, &stroke, effective_ts, None);
                        });
                    }
                    pixmap.stroke_path(
                        &built,
                        &paint,
                        &stroke,
                        effective_ts,
                        state.clip_mask.as_deref(),
                    );
                }
            }
            0x1B => {
                let rule_raw = reader.u8()?;
                let fill_rule = match rule_raw {
                    0 => FillRule::Winding,
                    1 => FillRule::EvenOdd,
                    _ => {
                        return Err(WireReader::wire_err(format!(
                            "invalid FillRule tag {rule_raw}"
                        )));
                    }
                };
                charge_path(&mut rasterized_path_cmds, path.cmds.len())?;
                if let Some(built) = path.build() {
                    if let Some(existing) = state.clip_mask.as_mut() {
                        if Rc::strong_count(existing) > 1 {
                            clip_mask_allocs = clip_mask_allocs.saturating_add(1);
                            clip_mask_bytes = clip_mask_bytes.saturating_add(mask_bytes_each);
                            if clip_mask_allocs > MAX_CLIP_MASK_ALLOCS
                                || clip_mask_bytes > MAX_CLIP_MASK_BYTES
                            {
                                return Err(WireReader::wire_err(
                                    "TCNV clip mask budget exceeded",
                                ));
                            }
                        }
                        Rc::make_mut(existing).intersect_path(
                            &built,
                            fill_rule,
                            true,
                            effective_ts,
                        );
                    } else {
                        clip_mask_allocs = clip_mask_allocs.saturating_add(1);
                        clip_mask_bytes = clip_mask_bytes.saturating_add(mask_bytes_each);
                        if clip_mask_allocs > MAX_CLIP_MASK_ALLOCS
                            || clip_mask_bytes > MAX_CLIP_MASK_BYTES
                        {
                            return Err(WireReader::wire_err("TCNV clip mask budget exceeded"));
                        }
                        if let Some(mut mask) = Mask::new(px_w, px_h) {
                            mask.fill_path(&built, fill_rule, true, effective_ts);
                            state.clip_mask = Some(Rc::new(mask));
                        }
                    }
                }
            }
            0x1C => {
                let x = reader.num()?;
                let y = reader.num()?;
                let w = reader.num()?;
                let h = reader.num()?;
                if let (Some(rect), Some(paint)) = (
                    Rect::from_xywh(x, y, w, h),
                    make_paint(&state.fill_style, state.global_alpha),
                ) {
                    if state.shadow.is_some() {
                        charge_shadow(&mut shadow_draws, &mut shadow_blur_pixels, &state)?;
                        draw_shadow_for_shape(&mut pixmap, &state, scale_f32, |scratch| {
                            let mut mp = Paint::default();
                            mp.set_color(Color::BLACK);
                            mp.anti_alias = true;
                            scratch.fill_rect(rect, &mp, effective_ts, None);
                        });
                    }
                    pixmap.fill_rect(rect, &paint, effective_ts, state.clip_mask.as_deref());
                }
            }
            0x1D => {
                let x = reader.num()?;
                let y = reader.num()?;
                let w = reader.num()?;
                let h = reader.num()?;
                if let (Some(built), Some(paint)) = (
                    rect_path(x, y, w, h),
                    make_paint(&state.stroke_style, state.global_alpha),
                ) {
                    let stroke = make_stroke(&state);
                    if state.shadow.is_some() {
                        charge_shadow(&mut shadow_draws, &mut shadow_blur_pixels, &state)?;
                        draw_shadow_for_shape(&mut pixmap, &state, scale_f32, |scratch| {
                            let mut mp = Paint::default();
                            mp.set_color(Color::BLACK);
                            mp.anti_alias = true;
                            scratch.stroke_path(&built, &mp, &stroke, effective_ts, None);
                        });
                    }
                    pixmap.stroke_path(
                        &built,
                        &paint,
                        &stroke,
                        effective_ts,
                        state.clip_mask.as_deref(),
                    );
                }
            }
            0x1E => {
                let x = reader.num()?;
                let y = reader.num()?;
                let w = reader.num()?;
                let h = reader.num()?;
                if let Some(rect) = Rect::from_xywh(x, y, w, h) {
                    let clear_paint = Paint {
                        shader: Shader::SolidColor(Color::TRANSPARENT),
                        blend_mode: BlendMode::Clear,
                        anti_alias: false,
                        force_hq_pipeline: false,
                        colorspace: resvg::tiny_skia::ColorSpace::SimpleSRGB,
                    };
                    pixmap.fill_rect(rect, &clear_paint, effective_ts, state.clip_mask.as_deref());
                }
            }
            0x1F => {
                let family = reader.str()?;
                if family.len() > MAX_FONT_FAMILY_BYTES {
                    return Err(WireReader::wire_err(format!(
                        "TCNV font family length {} exceeds {MAX_FONT_FAMILY_BYTES}",
                        family.len()
                    )));
                }
                state.font_family = Rc::from(family);
                state.font_size = reader.num()?.max(1.0);
                state.font_weight = reader.u16()?;
            }
            0x20 => {
                let raw = reader.u8()?;
                state.text_align = match raw {
                    0 => TextAlign::Left,
                    1 => TextAlign::Center,
                    2 => TextAlign::Right,
                    _ => {
                        return Err(WireReader::wire_err(format!(
                            "invalid TextAlign tag {raw}"
                        )));
                    }
                };
            }
            0x21 => {
                let raw = reader.u8()?;
                state.text_baseline = match raw {
                    0 => TextBaseline::Alphabetic,
                    1 => TextBaseline::Top,
                    2 => TextBaseline::Middle,
                    3 => TextBaseline::Bottom,
                    _ => {
                        return Err(WireReader::wire_err(format!(
                            "invalid TextBaseline tag {raw}"
                        )));
                    }
                };
            }
            0x22 | 0x23 => {
                let text = reader.str()?;
                let x = reader.num()?;
                let y = reader.num()?;
                if text.len() > MAX_TEXT_BYTES_PER_DRAW {
                    return Err(WireReader::wire_err(format!(
                        "TCNV text length {} exceeds {MAX_TEXT_BYTES_PER_DRAW}",
                        text.len()
                    )));
                }
                if !fonts.is_empty() && !text.is_empty() {
                    text_draws = text_draws.saturating_add(1);
                    total_text_bytes = total_text_bytes.saturating_add(text.len());
                    if text_draws > MAX_TEXT_DRAWS || total_text_bytes > MAX_TOTAL_TEXT_BYTES {
                        return Err(WireReader::wire_err("TCNV text budget exceeded"));
                    }
                    let resolver =
                        cached_fonts.get_or_insert_with(|| CachedFontResolver::new(fonts));
                    draw_canvas_text(
                        &mut pixmap,
                        &state,
                        TextDrawParams {
                            text: &text,
                            x,
                            y,
                            stroke: op == 0x23,
                            scale: scale_f32,
                            cached_fonts: resolver,
                        },
                    );
                }
            }
            _ => {
                return Err(WireReader::wire_err(format!(
                    "unknown TCNV opcode 0x{op:02x} at offset {}",
                    reader.pos - 1
                )));
            }
        }
    }

    if reader.pos != reader.bytes.len() {
        return Err(WireReader::wire_err(format!(
            "trailing bytes in TCNV stream: cursor={} length={}",
            reader.pos,
            reader.bytes.len()
        )));
    }

    rgba_from_pixmap(&pixmap)
}

pub fn render_canvas_ops_rgba(
    width: u32,
    height: u32,
    scale: f64,
    ops_bytes: &[u8],
    slots: &[f64],
) -> Result<RgbaImage, OffscreenError> {
    render_canvas_ops_rgba_with_fonts(width, height, scale, ops_bytes, slots, &[])
}

pub fn render_canvas_ops_png(
    width: u32,
    height: u32,
    scale: f64,
    ops_bytes: &[u8],
    slots: &[f64],
) -> Result<Vec<u8>, OffscreenError> {
    let rgba = render_canvas_ops_rgba(width, height, scale, ops_bytes, slots)?;
    encode_png(rgba.width(), rgba.height(), rgba.pixels())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::decode;
    use crate::test_util::build_minimal_test_ttf;

    struct WireWriter {
        bytes: Vec<u8>,
        ops: u32,
    }

    impl WireWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                ops: 0,
            }
        }

        fn op(&mut self, code: u8) {
            self.bytes.push(code);
            self.ops += 1;
        }

        fn u8(&mut self, v: u8) {
            self.bytes.push(v);
        }

        fn u16(&mut self, v: u16) {
            self.bytes.extend_from_slice(&v.to_le_bytes());
        }

        fn u32(&mut self, v: u32) {
            self.bytes.extend_from_slice(&v.to_le_bytes());
        }

        fn rgba(&mut self, r: u8, g: u8, b: u8, a: u8) {
            self.bytes.extend_from_slice(&[r, g, b, a]);
        }

        fn lit(&mut self, v: f64) {
            self.u8(0);
            self.bytes.extend_from_slice(&v.to_le_bytes());
        }

        fn slot(&mut self, idx: u32) {
            self.u8(1);
            self.u32(idx);
        }

        fn str(&mut self, s: &str) {
            self.u32(s.len() as u32);
            self.bytes.extend_from_slice(s.as_bytes());
        }

        fn finish(self) -> Vec<u8> {
            let mut out = Vec::with_capacity(12 + self.bytes.len());
            out.extend_from_slice(TCNV_MAGIC);
            out.extend_from_slice(&TCNV_VERSION.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&self.ops.to_le_bytes());
            out.extend_from_slice(&self.bytes);
            out
        }
    }

    fn px(img: &RgbaImage, x: u32, y: u32) -> [u8; 4] {
        let i = ((y * img.width() + x) * 4) as usize;
        [
            img.pixels()[i],
            img.pixels()[i + 1],
            img.pixels()[i + 2],
            img.pixels()[i + 3],
        ]
    }

    #[test]
    fn all_35_opcodes_slots_gradients_shadow_clip_scale_and_clear() {
        let mut w = WireWriter::new();
        // Save
        w.op(0x01);
        // Linear gradient red -> blue across 64x64
        w.op(0x09);
        w.u8(1);
        w.lit(0.0);
        w.lit(0.0);
        w.lit(64.0);
        w.lit(0.0);
        w.u16(2);
        w.lit(0.0);
        w.rgba(255, 0, 0, 255);
        w.lit(1.0);
        w.rgba(0, 0, 255, 255);
        w.op(0x1C);
        w.lit(0.0);
        w.lit(0.0);
        w.lit(64.0);
        w.lit(64.0);
        // Animatable slot green rect
        w.op(0x09);
        w.u8(0);
        w.rgba(0, 255, 0, 255);
        w.op(0x1C);
        w.slot(0);
        w.slot(1);
        w.lit(16.0);
        w.lit(16.0);
        // Unbound slot 99 -> 0.0
        w.op(0x1C);
        w.slot(99);
        w.lit(0.0);
        w.lit(2.0);
        w.lit(2.0);
        // Shadow + alpha + radial gradient circle + stroke with dash
        w.op(0x01);
        w.op(0x06);
        w.lit(0.9);
        w.op(0x07);
        w.rgba(0, 0, 0, 128);
        w.lit(2.0);
        w.lit(1.0);
        w.lit(1.0);
        w.op(0x10);
        w.op(0x15);
        w.lit(48.0);
        w.lit(48.0);
        w.lit(10.0);
        w.lit(0.0);
        w.lit(f64::from(TAU));
        w.u8(0);
        w.op(0x09);
        w.u8(2);
        w.lit(48.0);
        w.lit(48.0);
        w.lit(1.0);
        w.lit(48.0);
        w.lit(48.0);
        w.lit(10.0);
        w.u16(2);
        w.lit(0.0);
        w.rgba(255, 255, 0, 255);
        w.lit(1.0);
        w.rgba(255, 128, 0, 255);
        w.op(0x19);
        w.u8(0);
        w.op(0x0A);
        w.u8(0);
        w.rgba(255, 255, 255, 255);
        w.op(0x0B);
        w.lit(2.0);
        w.op(0x0C);
        w.u8(1);
        w.op(0x0D);
        w.u8(1);
        w.op(0x0E);
        w.lit(4.0);
        w.op(0x0F);
        w.u16(3); // odd dash count exercises duplication
        w.lit(4.0);
        w.lit(2.0);
        w.lit(3.0);
        w.lit(1.0);
        w.op(0x1A);
        w.op(0x08);
        w.op(0x02);
        // Transform / SetTransform / ResetTransform / Curves / Rect / RoundRect / Close / Clip / StrokeRect / ClearRect / Text
        w.op(0x03);
        w.lit(1.0);
        w.lit(0.0);
        w.lit(0.0);
        w.lit(1.0);
        w.lit(0.0);
        w.lit(0.0);
        w.op(0x04);
        w.lit(1.0);
        w.lit(0.0);
        w.lit(0.0);
        w.lit(1.0);
        w.lit(0.0);
        w.lit(0.0);
        w.op(0x05);
        w.op(0x10);
        w.op(0x11);
        w.lit(4.0);
        w.lit(40.0);
        w.op(0x12);
        w.lit(10.0);
        w.lit(40.0);
        w.op(0x13);
        w.lit(15.0);
        w.lit(35.0);
        w.lit(20.0);
        w.lit(40.0);
        w.op(0x14);
        w.lit(24.0);
        w.lit(45.0);
        w.lit(28.0);
        w.lit(35.0);
        w.lit(32.0);
        w.lit(40.0);
        w.op(0x16);
        w.lit(0.0);
        w.lit(0.0);
        w.lit(64.0);
        w.lit(64.0);
        w.op(0x17);
        w.lit(4.0);
        w.lit(4.0);
        w.lit(20.0);
        w.lit(20.0);
        w.lit(4.0);
        w.op(0x18);
        w.op(0x1B);
        w.u8(1);
        w.op(0x1D);
        w.lit(2.0);
        w.lit(2.0);
        w.lit(60.0);
        w.lit(60.0);
        w.op(0x1E);
        w.lit(0.0);
        w.lit(58.0);
        w.lit(6.0);
        w.lit(6.0);
        w.op(0x1F);
        w.str("TkyTest");
        w.lit(12.0);
        w.u16(700);
        w.op(0x20);
        w.u8(1);
        w.op(0x21);
        w.u8(2);
        w.op(0x22);
        w.str("Hi");
        w.lit(16.0);
        w.lit(16.0);
        w.op(0x23);
        w.str("!");
        w.lit(24.0);
        w.lit(16.0);
        w.op(0x02);

        let ops = w.finish();
        let img0 = render_canvas_ops_rgba(64, 64, 1.0, &ops, &[8.0, 8.0]).expect("frame 0");
        assert_eq!((img0.width(), img0.height()), (64, 64));
        let p_green = px(&img0, 12, 12);
        assert!(p_green[1] > 200 && p_green[0] < 60 && p_green[3] == 255, "got {p_green:?}");
        let p_left = px(&img0, 1, 30);
        assert!(p_left[0] > p_left[2], "left gradient {p_left:?}");
        let p_right = px(&img0, 62, 30);
        assert!(p_right[2] > p_right[0], "right gradient {p_right:?}");
        let p_cleared = px(&img0, 2, 60);
        assert_eq!(p_cleared[3], 0, "expected cleared alpha 0, got {p_cleared:?}");

        let img1 = render_canvas_ops_rgba(64, 64, 1.0, &ops, &[32.0, 8.0]).expect("frame 1");
        assert!(px(&img1, 12, 12)[0] > px(&img1, 12, 12)[1]);
        assert!(px(&img1, 40, 16)[1] > 200);

        let img2x = render_canvas_ops_rgba(64, 64, 2.0, &ops, &[8.0, 8.0]).expect("2x");
        assert_eq!((img2x.width(), img2x.height()), (128, 128));

        let png = render_canvas_ops_png(64, 64, 1.0, &ops, &[8.0, 8.0]).expect("png");
        let dec = decode(&png).expect("decode png");
        assert_eq!((dec.width(), dec.height()), (64, 64));

        let font = build_minimal_test_ttf();
        let with_font = render_canvas_ops_rgba_with_fonts(64, 64, 1.0, &ops, &[8.0, 8.0], &[&font])
            .expect("with font");
        assert_eq!((with_font.width(), with_font.height()), (64, 64));
    }

    #[test]
    fn fail_closed_wire_validation() {
        let cases: &[(&str, Vec<u8>)] = &[
            ("short", vec![0, 1, 2]),
            ("bad_magic", b"XXXX\x01\x00\x00\x00\x00\x00\x00\x00".to_vec()),
            ("bad_version", b"TCNV\x02\x00\x00\x00\x00\x00\x00\x00".to_vec()),
            ("bad_flags", b"TCNV\x01\x00\x01\x00\x00\x00\x00\x00".to_vec()),
            ("trailing", b"TCNV\x01\x00\x00\x00\x00\x00\x00\x00\xFF".to_vec()),
            ("unknown_op", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\xFE".to_vec()),
            ("op_limit", b"TCNV\x01\x00\x00\x00\x41\x42\x0F\x00".to_vec()),
            ("truncated_op", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x1C".to_vec()),
            ("bad_num_tag", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x06\x09".to_vec()),
            ("bad_paint_tag", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x09\x07".to_vec()),
            ("bad_fill_rule", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x19\x05".to_vec()),
            ("bad_line_cap", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x0C\x05".to_vec()),
            ("bad_line_join", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x0D\x05".to_vec()),
            ("bad_align", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x20\x05".to_vec()),
            ("bad_baseline", b"TCNV\x01\x00\x00\x00\x01\x00\x00\x00\x21\x05".to_vec()),
            ("bad_ccw", {
                let mut w = WireWriter::new();
                w.op(0x15);
                w.lit(1.0);
                w.lit(1.0);
                w.lit(1.0);
                w.lit(0.0);
                w.lit(1.0);
                w.u8(2);
                w.finish()
            }),
            ("bad_dash_limit", {
                let mut w = WireWriter::new();
                w.op(0x0F);
                w.u16(257);
                w.finish()
            }),
            ("bad_stop_limit", {
                let mut w = WireWriter::new();
                w.op(0x09);
                w.u8(1);
                w.lit(0.0);
                w.lit(0.0);
                w.lit(1.0);
                w.lit(1.0);
                w.u16(257);
                w.finish()
            }),
            ("bad_str_limit", {
                let mut w = WireWriter::new();
                w.op(0x22);
                w.u32(MAX_STR_BYTES + 1);
                w.finish()
            }),
            ("bad_utf8", {
                let mut w = WireWriter::new();
                w.op(0x22);
                w.u32(2);
                w.u8(0xFF);
                w.u8(0xFE);
                w.lit(0.0);
                w.lit(0.0);
                w.finish()
            }),
        ];
        for (name, data) in cases {
            let err = render_canvas_ops_rgba(8, 8, 1.0, data, &[])
                .expect_err(&format!("case {name} must fail"));
            assert_eq!(err.kind(), ErrorKind::InvalidWire, "case {name}");
        }
        let empty = b"TCNV\x01\x00\x00\x00\x00\x00\x00\x00";
        assert_eq!(
            render_canvas_ops_rgba(0, 8, 1.0, empty, &[])
                .expect_err("zero width")
                .kind(),
            ErrorKind::InvalidDimensions
        );
        assert_eq!(
            render_canvas_ops_rgba(8, 8, 0.0, empty, &[])
                .expect_err("zero scale")
                .kind(),
            ErrorKind::InvalidDimensions
        );
        assert_eq!(
            render_canvas_ops_rgba(4096, 4096, 1.0, empty, &[])
                .expect_err("budget")
                .kind(),
            ErrorKind::PixelBudgetExceeded
        );
    }

    #[test]
    fn enforces_canvas_resource_budgets_and_shares_saved_clip_masks() {
        // 256 nested Saves after a 2048x2048 clip mask share one Rc<Mask> instead of cloning 1 GiB.
        let mut save_w = WireWriter::new();
        save_w.op(0x16);
        save_w.lit(0.0);
        save_w.lit(0.0);
        save_w.lit(2048.0);
        save_w.lit(2048.0);
        save_w.op(0x1B);
        save_w.u8(0);
        for _ in 0..MAX_SAVE_DEPTH {
            save_w.op(0x01);
        }
        for _ in 0..MAX_SAVE_DEPTH {
            save_w.op(0x02);
        }
        assert!(render_canvas_ops_rgba(2048, 2048, 1.0, &save_w.finish(), &[]).is_ok());

        // Exceeding clip mask budget via save+clip copies fails closed.
        let mut clip_w = WireWriter::new();
        clip_w.op(0x16);
        clip_w.lit(0.0);
        clip_w.lit(0.0);
        clip_w.lit(16.0);
        clip_w.lit(16.0);
        clip_w.op(0x1B);
        clip_w.u8(0);
        for _ in 0..MAX_CLIP_MASK_ALLOCS {
            clip_w.op(0x01);
            clip_w.op(0x1B);
            clip_w.u8(0);
        }
        assert_eq!(
            render_canvas_ops_rgba(16, 16, 1.0, &clip_w.finish(), &[])
                .expect_err("clip budget")
                .kind(),
            ErrorKind::InvalidWire
        );

        // Repeated shadow draws hit the shadow budget.
        let mut sh_w = WireWriter::new();
        sh_w.op(0x07);
        sh_w.rgba(0, 0, 0, 255);
        sh_w.lit(4.0);
        sh_w.lit(1.0);
        sh_w.lit(1.0);
        for _ in 0..=MAX_SHADOW_DRAWS {
            sh_w.op(0x1D);
            sh_w.lit(0.0);
            sh_w.lit(0.0);
            sh_w.lit(4.0);
            sh_w.lit(4.0);
        }
        assert_eq!(
            render_canvas_ops_rgba(16, 16, 1.0, &sh_w.finish(), &[])
                .expect_err("shadow budget")
                .kind(),
            ErrorKind::InvalidWire
        );

        // Path command cap fails closed.
        let mut path_w = WireWriter::new();
        for _ in 0..=MAX_PATH_CMDS {
            path_w.op(0x11);
            path_w.lit(0.0);
            path_w.lit(0.0);
        }
        assert_eq!(
            render_canvas_ops_rgba(8, 8, 1.0, &path_w.finish(), &[])
                .expect_err("path cap")
                .kind(),
            ErrorKind::InvalidWire
        );

        // Oversized font family fails closed.
        let mut font_w = WireWriter::new();
        font_w.op(0x1F);
        font_w.str(&"a".repeat(MAX_FONT_FAMILY_BYTES + 1));
        font_w.lit(12.0);
        font_w.u16(400);
        assert_eq!(
            render_canvas_ops_rgba(8, 8, 1.0, &font_w.finish(), &[])
                .expect_err("font family cap")
                .kind(),
            ErrorKind::InvalidWire
        );

        // More than MAX_TEXT_DRAWS fails closed when fonts are provided.
        let font = build_minimal_test_ttf();
        let mut txt_w = WireWriter::new();
        for _ in 0..=MAX_TEXT_DRAWS {
            txt_w.op(0x22);
            txt_w.str("a");
            txt_w.lit(1.0);
            txt_w.lit(1.0);
        }
        assert_eq!(
            render_canvas_ops_rgba_with_fonts(8, 8, 1.0, &txt_w.finish(), &[], &[&font])
                .expect_err("text draw cap")
                .kind(),
            ErrorKind::InvalidWire
        );

        // Oversized image decode input fails closed.
        let huge = vec![0u8; 32 * 1024 * 1024 + 1];
        assert_eq!(
            decode(&huge).expect_err("huge image input").kind(),
            ErrorKind::DecodeFailed
        );
    }
}
