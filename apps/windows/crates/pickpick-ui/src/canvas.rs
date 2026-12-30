// version: 1.0
// author: wilbur
// decription: 原图请求键、纹理清理、缩放与直方图锚点

//! 原图请求键不含窗口大小和缩放。缩放只改绘制。
//! 换照片、换源、失效或移入回收站时先把纹理清掉，再解码。
//! 指定 JPG 失败就停在 JPG，不打开 RAW。指定 RAW 失败不改用内嵌 JPEG 或配对 JPG。

use std::sync::atomic::{AtomicU64, Ordering};

use pickpick_core::{compute_histogram, FileKind, PhotoAsset, SourceFile, RgbHistogram, SampleFrame, HISTOGRAM_BOX_HEIGHT, HISTOGRAM_BOX_WIDTH};
use pickpick_ffi::{decode_jpeg_bytes, decode_jpeg_scaled, decode_still_bytes, decode_still_scaled, develop_raw_display, JpegImage};
use pickpick_rules::{histogram_anchor, BudgetLimits};

use crate::copy::{JPG_MISSING, RAW_DEVELOP_FAILED};

pub const ZOOM_FIT: f64 = 1.0;
pub const ZOOM_STEP: f64 = 0.5;
pub const ZOOM_MAX: f64 = 5.0;
const HISTOGRAM_LONG_EDGE: u32 = 512;
static PIXEL_CLOCK: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DisplaySource {
    Jpeg,
    Raw,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DisplayRole {
    Single,
    Comparison,
}

/// 不含窗口宽高，也不含缩放。同一张照片放大时键不变，因此不重新解码。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OriginalRequestKey {
    pub library_id: String,
    pub content_version: u64,
    pub revision: u128,
    pub photo_id: String,
    pub source: DisplaySource,
    pub role: DisplayRole,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RgbaImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

#[derive(Clone, Debug)]
pub struct TextureSlot {
    pub key: Option<OriginalRequestKey>,
    pub rgba: Option<std::sync::Arc<Vec<u8>>>,
    pub width: u32,
    pub height: u32,
    pub failure: Option<String>,
    pub histogram: Option<RgbHistogram>,
    pub decodes: u32,
    pub pixel_version: u64,
}

impl Default for TextureSlot {
    fn default() -> Self {
        Self {
            key: None,
            rgba: None,
            width: 0,
            height: 0,
            failure: None,
            histogram: None,
            decodes: 0,
            pixel_version: 0,
        }
    }
}

impl TextureSlot {
    pub fn clear_pixels(&mut self) {
        self.rgba = None;
        self.width = 0;
        self.height = 0;
        self.failure = None;
        self.histogram = None;
        self.pixel_version = 0;
    }

    pub fn invalidate(&mut self) {
        self.clear_pixels();
        self.key = None;
    }

    /// 键变了就立刻清纹理。加载函数看到的是空槽，不能再画上一张。
    pub fn ensure<F>(&mut self, key: OriginalRequestKey, load: F)
    where
        F: FnOnce() -> Result<RgbaImage, String>,
    {
        if self.key.as_ref() == Some(&key) && (self.rgba.is_some() || self.failure.is_some()) {
            return;
        }
        self.clear_pixels();
        self.key = Some(key);
        self.decodes = self.decodes.saturating_add(1);
        match load().and_then(|image| {
            if rgba_len(image.width, image.height) == Some(image.rgba.len()) { Ok(image) } else { Err("图像像素尺寸无效".to_string()) }
        }) {
            Ok(image) => {
                self.pixel_version = PIXEL_CLOCK.fetch_add(1, Ordering::Relaxed);
                self.histogram = Some(histogram_of(&image));
                self.width = image.width;
                self.height = image.height;
                self.rgba = Some(std::sync::Arc::new(image.rgba));
                self.failure = None;
            }
            Err(message) => {
                self.failure = Some(message);
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CanvasView {
    pub zoom: f64,
    pub pan_x: f64,
    pub pan_y: f64,
    pub rotation_degrees: i32,
}

impl Default for CanvasView {
    fn default() -> Self {
        Self {
            zoom: ZOOM_FIT,
            pan_x: 0.0,
            pan_y: 0.0,
            rotation_degrees: 0,
        }
    }
}

impl CanvasView {
    pub fn zoom_by(&mut self, delta: f64) {
        self.zoom = zoom_step(self.zoom, delta);
        if self.zoom <= ZOOM_FIT {
            self.pan_x = 0.0;
            self.pan_y = 0.0;
        }
    }

    pub fn fit(&mut self) {
        self.zoom = ZOOM_FIT;
        self.pan_x = 0.0;
        self.pan_y = 0.0;
    }

    pub fn rotate_quarter(&mut self) {
        self.rotation_degrees = (self.rotation_degrees + 90).rem_euclid(360);
        self.fit();
    }
}

pub fn zoom_step(current: f64, delta: f64) -> f64 {
    let base = if current.is_finite() { current } else { ZOOM_FIT };
    (base + delta).clamp(ZOOM_FIT, ZOOM_MAX)
}

pub fn histogram_origin(canvas_x: f64, canvas_y: f64) -> (f64, f64) {
    histogram_anchor(canvas_x, canvas_y)
}

pub fn histogram_box() -> (f64, f64) {
    (f64::from(HISTOGRAM_BOX_WIDTH), f64::from(HISTOGRAM_BOX_HEIGHT))
}

pub fn source_file(photo: &PhotoAsset, source: DisplaySource) -> Option<&SourceFile> {
    match source {
        DisplaySource::Jpeg => photo.files.iter().find(|file| file.kind == FileKind::Jpeg)
            .or_else(|| photo.files.iter().find(|file| is_still_name(&file.relative_name))),
        DisplaySource::Raw => photo.files.iter().find(|file| file.kind == FileKind::Raw),
    }
}

fn is_still_name(name: &str) -> bool {
    matches!(
        name.rsplit('.').next().map(|extension| extension.to_ascii_lowercase()).as_deref(),
        Some("png" | "webp" | "avif" | "heic" | "heif")
    )
}

/// 显示显影的长边上限。0 表示不缩小；这里固定 2048，避免整幅传感器像素留在界面槽位。
pub const RAW_DISPLAY_LONG_EDGE: i32 = 2048;

// JPEG/WIC carry compressed bytes and RGB/RGBA conversion copies. RAW holds
// Bayer, float RGB, oriented output and the deliverable during development.
pub fn check_decode_budget(file: &SourceFile) -> Result<(), String> {
    let limits = BudgetLimits::current();
    let pixels = (file.pixel_width.max(0) as u64).saturating_mul(file.pixel_height.max(0) as u64);
    let raw = file.kind == FileKind::Raw;
    let input = file.version.byte_size;
    let workspace = if raw { 24 } else if file.kind == FileKind::Jpeg { 8 } else { 12 };
    let estimate = input.saturating_mul(if file.kind == FileKind::Other { 2 } else { 1 })
        .saturating_add(pixels.saturating_mul(workspace));
    if estimate > limits.decode_bytes || (!raw && pixels.saturating_mul(4) > limits.main_bytes) {
        return Err(format!("{} 解码预计 {} MiB，超过 1280 MiB 解码或 1024 MiB 主图额度", file.relative_name, estimate.div_ceil(1 << 20)));
    }
    Ok(())
}

/// 只打开请求的那一侧。JPG 失败不会读取 RAW。
pub fn load_requested<F>(photo: &PhotoAsset, source: DisplaySource, open: F) -> Result<RgbaImage, String>
where
    F: FnMut(&str) -> Result<Vec<u8>, String>,
{
    load_requested_scaled(photo, source, 0, open)
}

pub fn load_requested_scaled<F>(photo: &PhotoAsset, source: DisplaySource, max_long_edge: i32, mut open: F) -> Result<RgbaImage, String>
where
    F: FnMut(&str) -> Result<Vec<u8>, String>,
{
    if photo.sample.is_some() {
        return if source == DisplaySource::Jpeg {
            Ok(sample_image(photo.sample.as_ref().unwrap()))
        } else {
            Err(RAW_DEVELOP_FAILED.to_string())
        };
    }
    if let Some(file) = source_file(photo, source) {
        check_decode_budget(file)?;
    }
    match source {
        DisplaySource::Jpeg => {
            let file = source_file(photo, source).ok_or_else(|| JPG_MISSING.to_string())?;
            let bytes = open(&file.path)?;
            let image = if file.kind == FileKind::Jpeg {
                if max_long_edge > 0 { decode_jpeg_scaled(&bytes, max_long_edge)? } else { decode_jpeg_bytes(&bytes)? }
            } else {
                let result = if max_long_edge > 0 { decode_still_scaled(&bytes, max_long_edge) } else { decode_still_bytes(&bytes) };
                result.map_err(|message| format!("{message}：{}", file.path))?.0
            };
            Ok(rgb_to_rgba(image))
        }
        DisplaySource::Raw => {
            let Some(file) = source_file(photo, source) else {
                return Err(RAW_DEVELOP_FAILED.to_string());
            };
            let _ = &mut open;
            let edge = if max_long_edge > 0 { max_long_edge } else { RAW_DISPLAY_LONG_EDGE };
            let image = develop_raw_display(&file.path, edge).map_err(|message| {
                if message.starts_with(RAW_DEVELOP_FAILED) {
                    message
                } else {
                    format!("{RAW_DEVELOP_FAILED}：{message}")
                }
            })?;
            if rgba_len(image.width, image.height) != Some(image.rgba.len()) {
                return Err(RAW_DEVELOP_FAILED.to_string());
            }
            Ok(RgbaImage {
                width: image.width,
                height: image.height,
                rgba: image.rgba,
            })
        }
    }
}

pub fn placed_size(image_width: f64, image_height: f64, rotation_degrees: i32) -> (f64, f64) {
    if rotation_degrees.rem_euclid(180) == 90 {
        (image_height, image_width)
    } else {
        (image_width, image_height)
    }
}

/// 共享的平移指令在每一侧按自己的图像夹紧。没有溢出的轴保持 0。
pub fn clamp_pan(
    pan_x: f64,
    pan_y: f64,
    canvas_width: f64,
    canvas_height: f64,
    image_width: f64,
    image_height: f64,
    zoom: f64,
    rotation_degrees: i32,
) -> (f64, f64) {
    let (width, height) = placed_size(image_width, image_height, rotation_degrees);
    if width <= 0.0 || height <= 0.0 || canvas_width <= 0.0 || canvas_height <= 0.0 {
        return (0.0, 0.0);
    }
    let fit = (canvas_width / width).min(canvas_height / height);
    let scale = fit * zoom.max(0.0);
    let limit_x = ((width * scale - canvas_width) * 0.5).max(0.0);
    let limit_y = ((height * scale - canvas_height) * 0.5).max(0.0);
    (pan_x.clamp(-limit_x, limit_x), pan_y.clamp(-limit_y, limit_y))
}

pub(crate) fn rgb_to_rgba(image: JpegImage) -> RgbaImage {
    let mut rgba = Vec::with_capacity(image.rgb.len() / 3 * 4);
    for chunk in image.rgb.chunks_exact(3) {
        rgba.extend_from_slice(&[chunk[0], chunk[1], chunk[2], 255]);
    }
    RgbaImage {
        width: image.width,
        height: image.height,
        rgba,
    }
}

fn sample_image(frame: &SampleFrame) -> RgbaImage {
    let mut hash = 17u32;
    for byte in frame.scene.bytes() {
        hash = hash.wrapping_mul(33).wrapping_add(u32::from(byte));
    }
    hash = hash.wrapping_add(frame.frame as u32 * 17);
    let rgba = vec![
        (hash & 0xff) as u8,
        ((hash >> 8) & 0xff) as u8,
        ((hash >> 16) & 0xff) as u8,
        255,
    ];
    RgbaImage {
        width: 1,
        height: 1,
        rgba,
    }
}

fn histogram_of(image: &RgbaImage) -> RgbHistogram {
    let (width, height, rgba) = downsample(image, HISTOGRAM_LONG_EDGE);
    compute_histogram(&rgba, width, height)
}

pub fn rgba_len(width: u32, height: u32) -> Option<usize> {
    if width == 0 || height == 0 { return None; }
    (width as usize).checked_mul(height as usize)?.checked_mul(4)
}

pub fn downsample(image: &RgbaImage, long_edge: u32) -> (u32, u32, Vec<u8>) {
    resize_rgba(&image.rgba, image.width, image.height, long_edge).unwrap_or_default()
}

pub fn resize_rgba(pixels: &[u8], source_width: u32, source_height: u32, long_edge: u32) -> Result<(u32, u32, Vec<u8>), String> {
    if rgba_len(source_width, source_height) != Some(pixels.len()) || long_edge == 0 {
        return Err("图像像素尺寸无效".to_string());
    }
    let source_long = source_width.max(source_height);
    if source_long <= long_edge {
        return Ok((source_width, source_height, pixels.to_vec()));
    }
    let scale = f64::from(long_edge) / f64::from(source_long);
    let width = ((f64::from(source_width) * scale).round() as u32).clamp(1, long_edge);
    let height = ((f64::from(source_height) * scale).round() as u32).clamp(1, long_edge);
    let size = rgba_len(width, height).ok_or_else(|| "缩放图像尺寸过大".to_string())?;
    let mut rgba = Vec::new();
    rgba.try_reserve_exact(size).map_err(|_| "没有足够内存缩放图像".to_string())?;
    rgba.resize(size, 0);
    for y in 0..height {
        let source_y = ((u64::from(y) * u64::from(source_height)) / u64::from(height)) as usize;
        for x in 0..width {
            let source_x = ((u64::from(x) * u64::from(source_width)) / u64::from(width)) as usize;
            let from = (source_y * source_width as usize + source_x) * 4;
            let to = (y as usize * width as usize + x as usize) * 4;
            rgba[to..to + 4].copy_from_slice(&pixels[from..from + 4]);
        }
    }
    Ok((width, height, rgba))
}

#[cfg(test)]
mod tests {
    use super::*;
    use pickpick_core::{CaptureTime, FileKind, FileVersion, SourceFile, TimeSource};

    fn file(path: &str, kind: FileKind) -> SourceFile {
        SourceFile {
            path: path.to_string(),
            relative_name: path.to_string(),
            kind,
            version: FileVersion {
                device: 1,
                inode: 2,
                file_type: 0,
                byte_size: 10,
                modified: None,
                changed: None,
            },
            content_version: 3,
            pixel_width: 0,
            pixel_height: 0,
            exif_orientation: 1,
        }
    }

    fn photo(files: Vec<SourceFile>) -> PhotoAsset {
        PhotoAsset {
            id: "4138".to_string(),
            library_id: "lib".to_string(),
            display_name: "DSC_4138.JPG".to_string(),
            files,
            captured: CaptureTime {
                source: TimeSource::JpegCapture,
                year: 2026,
                month: 6,
                day: 18,
                hour: 6,
                minute: 14,
                second: 0,
                nanosecond: 0,
                utc_offset_minutes: None,
            },
            sample: None,
        }
    }

    #[test]
    fn zoom_does_not_change_the_request_key_or_decode_again() {
        let key = OriginalRequestKey {
            library_id: "lib".to_string(),
            content_version: 3,
            revision: 7,
            photo_id: "4138".to_string(),
            source: DisplaySource::Jpeg,
            role: DisplayRole::Single,
        };
        let mut slot = TextureSlot::default();
        let mut view = CanvasView::default();
        slot.ensure(key.clone(), || {
            Ok(RgbaImage {
                width: 2,
                height: 2,
                rgba: vec![255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 1, 2, 3, 255],
            })
        });
        assert_eq!(slot.decodes, 1);
        view.zoom_by(ZOOM_STEP);
        view.zoom_by(ZOOM_STEP);
        assert_eq!(view.zoom, 2.0);
        let zoomed = key.clone();
        slot.ensure(zoomed, || panic!("缩放不能重新解码"));
        assert_eq!(slot.decodes, 1);
        assert!(slot.rgba.is_some());
        assert!(slot.key.as_ref().unwrap().photo_id == "4138");
        let _ = view;
    }

    #[test]
    fn changing_photo_clears_the_previous_texture_before_load() {
        let mut slot = TextureSlot::default();
        let first = OriginalRequestKey {
            library_id: "lib".to_string(),
            content_version: 3,
            revision: 1,
            photo_id: "4138".to_string(),
            source: DisplaySource::Jpeg,
            role: DisplayRole::Single,
        };
        slot.ensure(first, || {
            Ok(RgbaImage {
                width: 1,
                height: 1,
                rgba: vec![9, 9, 9, 255],
            })
        });
        let second = OriginalRequestKey {
            library_id: "lib".to_string(),
            content_version: 3,
            revision: 1,
            photo_id: "4139".to_string(),
            source: DisplaySource::Jpeg,
            role: DisplayRole::Single,
        };
        slot.ensure(second, || Err("无法解码 JPEG".to_string()));
        assert!(slot.rgba.is_none());
        assert!(slot.histogram.is_none());
        assert_eq!(slot.width, 0);
        assert_eq!(slot.failure.as_deref(), Some("无法解码 JPEG"));
        assert_eq!(slot.key.as_ref().map(|key| key.photo_id.as_str()), Some("4139"));
    }

    #[test]
    fn jpeg_failure_does_not_open_raw() {
        let asset = photo(vec![file("DSC_4138.JPG", FileKind::Jpeg), file("DSC_4138.RW2", FileKind::Raw)]);
        let mut opened = Vec::new();
        let error = load_requested(&asset, DisplaySource::Jpeg, |path| {
            opened.push(path.to_string());
            Err("无法解码 JPEG".to_string())
        })
        .unwrap_err();
        assert_eq!(opened, vec!["DSC_4138.JPG".to_string()]);
        assert!(!error.contains("RW2"));
        let raw = load_requested(&asset, DisplaySource::Raw, |path| {
            opened.push(path.to_string());
            Ok(vec![1, 2, 3])
        })
        .unwrap_err();
        assert!(raw.starts_with(RAW_DEVELOP_FAILED), "{raw}");
        assert!(!raw.contains("内嵌"));
        assert_eq!(opened.len(), 1);
    }

    #[test]
    fn histogram_sits_on_the_canvas_origin() {
        assert_eq!(histogram_origin(24.0, 80.0), (36.0, 92.0));
        assert_eq!(histogram_box(), (138.0, 84.0));
        let (pan_x, pan_y) = clamp_pan(40.0, -40.0, 100.0, 100.0, 50.0, 50.0, 1.0, 0);
        assert_eq!((pan_x, pan_y), (0.0, 0.0));
        let (pan_x, pan_y) = clamp_pan(1000.0, 1000.0, 100.0, 80.0, 100.0, 50.0, 5.0, 90);
        assert!(pan_x < 1000.0 && pan_y < 1000.0);
        assert_eq!(zoom_step(5.0, 0.5), 5.0);
        assert_eq!(zoom_step(1.0, -0.5), 1.0);
    }
}
