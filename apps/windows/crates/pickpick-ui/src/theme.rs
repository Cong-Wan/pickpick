// version: 1.0
// author: wilbur
// decription: 固定 sRGB 颜色、窗口 DIP 与两套界面字体

//! 颜色是方案 5.5 的 sRGB 令牌。不读取 Windows 深色主题，也不跟系统变色。
//! 英文和数字用 Segoe UI Variable Text，中文用 Microsoft YaHei UI。

pub const INITIAL_WIDTH: f64 = 1360.0;
pub const INITIAL_HEIGHT: f64 = 860.0;
pub const MIN_WIDTH: f64 = 960.0;
pub const MIN_HEIGHT: f64 = 640.0;
pub const NARROW_WIDTH: f64 = 960.0;
pub const SHORT_HEIGHT: f64 = 780.0;

pub const FONT_LATIN: &str = "Segoe UI Variable Text";
pub const FONT_CJK: &str = "Microsoft YaHei UI";
pub const FOLLOWS_SYSTEM_THEME: bool = false;
pub const ICON_STROKE: f64 = 1.5;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Srgb {
    pub red: u8,
    pub green: u8,
    pub blue: u8,
    pub alpha: u8,
}

impl Srgb {
    pub const fn rgb(value: u32) -> Self {
        Self {
            red: ((value >> 16) & 0xff) as u8,
            green: ((value >> 8) & 0xff) as u8,
            blue: (value & 0xff) as u8,
            alpha: 255,
        }
    }

    pub const fn with_alpha(self, alpha: u8) -> Self {
        Self { alpha, ..self }
    }
}

pub const BACKGROUND: Srgb = Srgb::rgb(0xF5F6F8);
pub const SURFACE: Srgb = Srgb::rgb(0xFFFFFF);
pub const DIVIDER: Srgb = Srgb::rgb(0xE0E3E9);
pub const TEXT: Srgb = Srgb::rgb(0x1B1F27);
pub const SECONDARY: Srgb = Srgb::rgb(0x636C7B);
pub const ACCENT: Srgb = Srgb::rgb(0x1769ED);
pub const SELECTED: Srgb = Srgb::rgb(0xE9F1FF);
pub const CANVAS: Srgb = Srgb::rgb(0xE9EAEC);
pub const KEEP: Srgb = Srgb::rgb(0x168058);
pub const DELETE: Srgb = Srgb::rgb(0xD73D3D);
// Small warning labels need a higher contrast on the light canvas and background.
pub const DELETE_TEXT: Srgb = Srgb::rgb(0xB92F2F);
pub const LIKE: Srgb = Srgb::rgb(0xE23867);

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Metrics {
    pub width: f64,
    pub height: f64,
}

impl Metrics {
    pub fn new(width: f64, height: f64) -> Self {
        Self { width, height }
    }

    pub fn narrow(self) -> bool {
        self.width <= NARROW_WIDTH
    }

    pub fn short(self) -> bool {
        self.height <= SHORT_HEIGHT
    }

    pub fn header_height(self) -> f64 {
        if self.short() {
            54.0
        } else {
            60.0
        }
    }
}

pub fn is_cjk(ch: char) -> bool {
    matches!(
        ch,
        '\u{3000}'..='\u{303F}' | '\u{3400}'..='\u{9FFF}' | '\u{F900}'..='\u{FAFF}' | '\u{FF00}'..='\u{FFEF}'
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window_dip_and_tokens_do_not_follow_dark_theme() {
        assert_eq!((INITIAL_WIDTH, INITIAL_HEIGHT), (1360.0, 860.0));
        assert_eq!((MIN_WIDTH, MIN_HEIGHT), (960.0, 640.0));
        assert!(!FOLLOWS_SYSTEM_THEME);
        assert_eq!(BACKGROUND, Srgb::rgb(0xF5F6F8));
        assert_eq!(ACCENT, Srgb::rgb(0x1769ED));
        assert_eq!(LIKE, Srgb::rgb(0xE23867));
        assert_eq!(FONT_LATIN, "Segoe UI Variable Text");
        assert_eq!(FONT_CJK, "Microsoft YaHei UI");
        assert!(Metrics::new(960.0, 860.0).narrow());
        assert!(!Metrics::new(1360.0, 860.0).narrow());
        assert!(Metrics::new(1360.0, 780.0).short());
        assert!(!Metrics::new(1360.0, 860.0).short());
        assert_eq!(ICON_STROKE, 1.5);
    }
}
