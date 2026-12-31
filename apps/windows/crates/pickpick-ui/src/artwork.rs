// version: 1.0
// author: wilbur
// decription: 界面图层、圆角裁切、缩略图采样与首页照片

use super::{blend, blit_rgba_region, fill_rect, line, ButtonCmd, ButtonStyle, DisplayList, IconKind, Srgb};
use crate::canvas::RgbaImage;
use crate::present::{IconCmd, RectCmd, ThumbnailCmd};
use crate::theme::{ACCENT, BACKGROUND, CANVAS, DELETE_TEXT, DIVIDER, SECONDARY, SELECTED, SURFACE};

#[path = "symbols.rs"]
mod symbols;

type Bounds = (f64, f64, f64, f64);

pub(super) struct Painter<'a> {
    pub pixels: &'a mut [u8],
    pub width: u32,
    pub height: u32,
    pub scale: f64,
}

fn distance((x, y, w, h): Bounds, radius: f64, px: f64, py: f64) -> f64 {
    let dx = (px - x - w * 0.5).abs() - w * 0.5 + radius;
    let dy = (py - y - h * 0.5).abs() - h * 0.5 + radius;
    if dx <= 0.0 || dy <= 0.0 { return dx.max(dy) - radius; }
    (dx * dx + dy * dy).sqrt() - radius
}

fn fade(color: Srgb, coverage: f64) -> Srgb {
    color.with_alpha((f64::from(color.alpha) * coverage.clamp(0.0, 1.0)).round() as u8)
}

fn mix(a: Srgb, b: Srgb, weight: f64) -> Srgb {
    let channel = |x: u8, y: u8| (f64::from(x) + (f64::from(y) - f64::from(x)) * weight).round() as u8;
    Srgb { red: channel(a.red, b.red), green: channel(a.green, b.green), blue: channel(a.blue, b.blue), alpha: channel(a.alpha, b.alpha) }
}

fn sample(image: &RgbaImage, u: f64, v: f64) -> Srgb {
    let w = image.width as usize;
    let h = image.height as usize;
    let x = (u * w as f64 - 0.5).clamp(0.0, (w - 1) as f64);
    let y = (v * h as f64 - 0.5).clamp(0.0, (h - 1) as f64);
    let left = x as usize;
    let top = y as usize;
    let index = (top * w + left) * 4;
    let dx = if left + 1 < w { 4 } else { 0 };
    let dy = if top + 1 < h { 4 * w } else { 0 };
    let fx = ((x - left as f64) * 256.0) as u32;
    let fy = ((y - top as f64) * 256.0) as u32;
    let channel = |offset| {
        let p = index + offset;
        let get = |i: usize| u32::from(image.rgba[i]);
        let row = |i| get(i) * (256 - fx) + get(i + dx) * fx;
        ((row(p) * (256 - fy) + row(p + dy) * fy + 32768) >> 16) as u8
    };
    Srgb { red: channel(0), green: channel(1), blue: channel(2), alpha: 255 }
}

impl Painter<'_> {
    fn area(&mut self, (x, y, w, h): Bounds, color: impl Fn(f64, f64) -> Srgb) {
        let scale = self.scale;
        let x0 = (x * scale).floor() as u32;
        let y0 = (y * scale).floor() as u32;
        let x1 = ((x + w) * scale).ceil().min(self.width as f64) as u32;
        let y1 = ((y + h) * scale).ceil().min(self.height as f64) as u32;
        for py in y0..y1 {
            let cy = (py as f64 + 0.5) / scale;
            for px in x0..x1 {
                let pixel = color((px as f64 + 0.5) / scale, cy);
                blend(self.pixels, self.width, px, py, pixel);
            }
        }
    }

    fn panel(&mut self, bounds: Bounds, radius: f64, fill: Srgb, edge: Srgb, stroke: f64) {
        let scale = self.scale;
        let radius = radius.min(bounds.2 * 0.5).min(bounds.3 * 0.5);
        self.area(bounds, |x, y| {
            let d = distance(bounds, radius, x, y);
            let inner = (0.5 - (d + stroke) * scale).clamp(0.0, 1.0);
            let color = if inner >= 1.0 { fill } else if inner <= 0.0 { edge } else { mix(edge, fill, inner) };
            fade(color, 0.5 - d * scale)
        });
    }

    fn shadow(&mut self, (x, y, w, h): Bounds, radius: f64, offset: f64, blur: f64, color: Srgb) {
        let pad = blur * 2.5;
        self.area((x - pad, y + offset - pad, w + pad * 2.0, h + pad * 2.0), |px, py| {
            let d = distance((x, y + offset, w, h), radius, px, py).max(0.0) / blur;
            fade(color, (-d * d * 0.5).exp())
        });
    }

    pub(super) fn rect(&mut self, rect: &RectCmd, overlay: bool) {
        let bounds = (rect.x, rect.y, rect.width, rect.height);
        if rect.radius == 0.0 {
            fill_rect(self.pixels, self.width, self.height, self.scale, rect.x, rect.y, rect.width, rect.height, rect.color);
            return;
        }
        if overlay && rect.radius == 20.0 {
            self.shadow(bounds, rect.radius, 24.0, 35.0, Srgb::rgb(0x192740).with_alpha(34));
            self.shadow(bounds, rect.radius, 3.0, 6.0, Srgb::rgb(0x192740).with_alpha(12));
        }
        self.panel(bounds, rect.radius, rect.color, rect.color, 0.0);
    }

    pub(super) fn layer(&mut self, list: &DisplayList, overlay: bool) {
        let buttons = if overlay { &list.overlay_buttons } else { &list.buttons };
        for button in buttons { self.button(button); }
        for thumb in list.thumbnails.iter().filter(|thumb| thumb.overlay == overlay) {
            if let Some(clip) = &thumb.clip {
                self.thumbnail(thumb, clip);
            } else if let Some(Ok(image)) = &thumb.value {
                blit_rgba_region(self.pixels, self.width, self.height, self.scale, thumb.x, thumb.y, thumb.width, thumb.height,
                    image.width, image.height, &image.rgba, true);
            }
        }
        if !overlay { for rect in &list.decals { self.rect(rect, false); } }
        for icon in list.icons.iter().filter(|icon| icon.overlay == overlay) {
            if icon.kind == IconKind::Prints {
                let active = buttons.iter().any(|button| button.style == ButtonStyle::DropZone && button.hovered);
                self.prints(icon, active);
            } else {
                self.symbol(icon);
            }
        }
    }

    fn thumbnail(&mut self, thumb: &ThumbnailCmd, clip: &RectCmd) {
        let (x, y, w, h) = (thumb.x, thumb.y, thumb.width, thumb.height);
        if w <= 0.0 || h <= 0.0 { return; }
        let image = thumb.value.as_ref().and_then(|value| value.as_ref().ok());
        let aspect = image.map_or(1.0, |image| image.width as f64 / image.height as f64);
        let sparse = thumb.sparse && pickpick_rules::normal_card_uses_sparse_fill(w, h, aspect);
        let ratio = w / h / aspect;
        let scale = self.scale;
        let bounds = (clip.x, clip.y, clip.width, clip.height);
        self.area((x, y, w, h), |px, py| {
            let opacity = 0.5 - distance(bounds, clip.radius, px, py) * scale;
            if opacity <= 0.0 || px < x || px >= x + w || py < y || py >= y + h { return CANVAS.with_alpha(0); }
            let Some(image) = image else { return fade(CANVAS, opacity); };
            let (u, v) = ((px - x) / w - 0.5, (py - y) / h - 0.5);
            if sparse {
                let (a, b) = (u * ratio.max(1.0), v / ratio.min(1.0));
                if a.abs() <= 0.5 && b.abs() <= 0.5 { return fade(sample(image, a + 0.5, b + 0.5), opacity); }
            }
            let pixel = sample(image, u * ratio.min(1.0) + 0.5, v / ratio.max(1.0) + 0.5);
            fade(if sparse { mix(pixel, Srgb::rgb(0), 0.45) } else { pixel }, opacity)
        });
    }

    pub(super) fn button(&mut self, button: &ButtonCmd) {
        let hit = &button.hit;
        let bounds = (hit.x, hit.y, hit.width, hit.height);
        let hover = button.hovered;
        let (fill, edge, radius) = match button.style {
            ButtonStyle::DropZone => { self.dropzone(bounds, hover, button.pressed); return; }
            ButtonStyle::Quiet if !hover => return,
            ButtonStyle::Quiet => (BACKGROUND, BACKGROUND, 8.0),
            ButtonStyle::Close => {
                let color = if hover { DIVIDER } else { Srgb::rgb(0xF0F2F5) };
                (color, color, 14.0)
            }
            ButtonStyle::Segment(active) => {
                if !active && !hover { return; }
                if active { self.shadow(bounds, 7.0, 1.0, 2.0, Srgb::rgb(0x223C61).with_alpha(22)); }
                let color = if active { SURFACE } else { BACKGROUND };
                (color, color, 7.0)
            }
            ButtonStyle::Day(active) => {
                let color = if active { SELECTED } else if hover { BACKGROUND } else { SURFACE };
                (color, color, 10.0)
            }
            ButtonStyle::Tile(focus) => {
                if hover { self.shadow(bounds, 13.0, 5.0, 7.0, Srgb::rgb(0x263C66).with_alpha(14)); }
                (SURFACE, if focus { ACCENT } else if hover { Srgb::rgb(0xAEC9F8) } else { DIVIDER }, 13.0)
            }
            ButtonStyle::Folder | ButtonStyle::Primary => {
                if button.style == ButtonStyle::Folder { self.shadow(bounds, 10.0, 3.0, 4.0, ACCENT.with_alpha(20)); }
                let color = if button.pressed { Srgb::rgb(0x0D4DAF) } else if hover { Srgb::rgb(0x105FD9) } else { ACCENT };
                (color, color, 10.0)
            }
            ButtonStyle::Selected => (SELECTED, ACCENT, 8.0),
            ButtonStyle::Destructive => (if button.pressed { Srgb::rgb(0x862020) } else if hover { Srgb::rgb(0xA32121) } else { DELETE_TEXT }, DELETE_TEXT, 8.0),
            ButtonStyle::Danger => (if hover { Srgb::rgb(0xFFE4E3) } else { Srgb::rgb(0xFFF2F1) }, Srgb::rgb(0xE39B9B), 8.0),
            ButtonStyle::Disabled => (BACKGROUND, DIVIDER, 8.0),
            ButtonStyle::Card => (if hover { Srgb::rgb(0xF6F9FF) } else { SURFACE }, if hover { Srgb::rgb(0x8FB5FA) } else { DIVIDER }, 13.0),
            ButtonStyle::Standard => (if hover { BACKGROUND } else { SURFACE }, if hover { Srgb::rgb(0xA8B2C2) } else { DIVIDER }, 8.0),
            ButtonStyle::Checkbox { checked, locked } => {
                let (x, y) = (hit.x + 11.0, hit.y + hit.height / 2.0 - 10.0);
                let fill = if locked { BACKGROUND } else if checked { ACCENT } else { SURFACE };
                let edge = if locked { DIVIDER } else if checked || hover { ACCENT } else { SECONDARY };
                self.panel((x, y, 20.0, 20.0), 4.0, fill, edge, 1.0);
                if checked && !locked { self.symbol(&IconCmd { kind: IconKind::Check, x: x + 2.0, y: y + 2.0, size: 16.0, color: SURFACE, overlay: false }); }
                return;
            }
        };
        let pressed = button.pressed && !matches!(button.style, ButtonStyle::Primary | ButtonStyle::Folder | ButtonStyle::Destructive);
        self.panel(bounds, radius, if pressed { mix(fill, ACCENT, 0.13) } else { fill }, edge, 1.0);
    }

    fn dropzone(&mut self, bounds: Bounds, hover: bool, pressed: bool) {
        let (x, y, w, h) = bounds;
        let edge = if hover { Srgb::rgb(0x6F9BE5) } else { Srgb::rgb(0xB5BFCE) };
        let scale = self.scale;
        let span = self.width.max(self.height) as f64 / scale * 0.58;
        self.area(bounds, |px, py| {
            let d = distance(bounds, 19.0, px, py);
            let dx = px - x - w / 2.0;
            let dy = py - y - h * 0.2;
            let glow = (1.0 - (dx * dx + dy * dy).sqrt() / span).max(0.0);
            let mut color = if pressed { SELECTED } else { mix(SURFACE, Srgb::rgb(0xF4F8FF), glow) };
            if d > -2.0 {
                let along = if (px - x).min(x + w - px) < (py - y).min(y + h - py) { py - y } else { px - x };
                if along % 8.5 < 5.0 { color = mix(color, edge, (0.5 + (d + 1.5) * scale).clamp(0.0, 1.0)); }
            }
            fade(color, 0.5 - d * scale)
        });
    }

    fn prints(&mut self, icon: &IconCmd, active: bool) {
        static COVERS: std::sync::OnceLock<[Option<RgbaImage>; 3]> = std::sync::OnceLock::new();
        let covers = COVERS.get_or_init(|| {
            let bytes: [&[u8]; 3] = [include_bytes!("../../../resources/covers/ridge.jpg"), include_bytes!("../../../resources/covers/forest.jpg"), include_bytes!("../../../resources/covers/peak.jpg")];
            bytes.map(|data| pickpick_ffi::decode_jpeg_bytes(data).ok().map(crate::canvas::rgb_to_rgba))
        });
        let w = icon.size;
        let h = w * 0.82 * 0.84;
        let cx = icon.x + w * 0.5;
        let cy = icon.y + w * 0.41;
        let spin = if active { 16.0 } else { 14.0 };
        let spread = w * if active { 0.61 } else { 0.56 };
        let small = if active { 0.92 } else { 0.91 };
        let drop = h * if active { 0.09 } else { 0.11 };
        for (index, dx, dy, angle, factor, shade) in [
            (0, -spread, drop, -spin, small, 22),
            (1, spread, drop, spin, small, 15),
            (2, 0.0, -h * if active { 0.06 } else { 0.02 }, 0.0, 1.0, 0),
        ] {
            let image = covers[index].as_ref();
            let (sin, cos) = f64::to_radians(angle).sin_cos();
            let (mx, my) = (cx + dx, cy + dy);
            let (pw, ph) = (w * factor, h * factor);
            let pad = 44.0;
            let scale = self.scale;
            self.area((mx - pw / 2.0 - pad, my - ph / 2.0 - pad, pw + pad * 2.0, ph + pad * 2.0), |px, py| {
                let u = (px - mx) * cos + (py - my) * sin + pw * 0.5;
                let v = (py - my) * cos - (px - mx) * sin + ph * 0.5;
                let bounds = (0.0, 0.0, pw, ph);
                let d = distance(bounds, 9.0, u, v);
                if d * scale > 0.5 {
                    let shadow = distance(bounds, 9.0, u - sin * 9.0, v - cos * 9.0).max(0.0);
                    let alpha = 23.0 * (-shadow * shadow / 180.0).exp() + 16.0 * (-d * d / 22.0).exp();
                    return Srgb::rgb(0x162339).with_alpha(alpha.round() as u8);
                }
                let border = 4.0 * factor;
                let (iw, ih) = (pw - 2.0 * border, ph - 2.0 * border);
                let frame = Srgb::rgb(0xFFFFFF - u32::from(shade) * 0x010101);
                if u < border || u > pw - border || v < border || v > ph - border { return fade(frame, 0.5 - d * scale); }
                let Some(image) = image else { return CANVAS; };
                let ratio = (iw / ih) / (image.width as f64 / image.height as f64);
                let anchor = [0.0, 1.0, 0.5][index];
                let x = ((u - border) / iw - anchor) * ratio.min(1.0) + anchor;
                let y = ((v - border) / ih - 0.5) / ratio.max(1.0) + 0.5;
                let pixel = sample(image, x, y);
                Srgb { red: pixel.red.saturating_sub(shade), green: pixel.green.saturating_sub(shade), blue: pixel.blue.saturating_sub(shade), alpha: 255 }
            });
        }
        let (x, y) = (cx + w * 0.5 - 26.0, cy + h * 0.5 - w * 0.0328 - 39.0);
        self.shadow((x, y, 39.0, 39.0), 19.5, 3.0, 3.5, Srgb::rgb(0x162339).with_alpha(40));
        self.panel((x, y, 39.0, 39.0), 19.5, ACCENT, SURFACE, 3.0);
        self.stroke(x + 11.0, y + 19.5, x + 28.0, y + 19.5, 2.6, SURFACE);
        self.stroke(x + 19.5, y + 11.0, x + 19.5, y + 28.0, 2.6, SURFACE);
    }

    fn stroke(&mut self, x: f64, y: f64, end: f64, bottom: f64, thickness: f64, color: Srgb) {
        let s = self.scale;
        line(self.pixels, self.width, self.height, x * s, y * s, end * s, bottom * s, thickness * s, color);
    }
}
