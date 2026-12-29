// version: 1.0
// author: wilbur
// decription: RGB 直方图采样、平滑与分位归一化

//! RGB 直方图。调用方已经准备好采样后的预乘 RGBA8，本函数不再缩放。
//!
//! 平滑、98.5% 分位和夹紧与 `rgbHistogramView.swift` 的 `compute` 相同。
//! 端点邻居截断，不环绕。空数据尺度为 1。非空尺度是 `max(1, 分位值)`，不是通道最大值。

pub const HISTOGRAM_BOX_WIDTH: f32 = 138.0;
pub const HISTOGRAM_BOX_HEIGHT: f32 = 84.0;

#[derive(Clone, Debug, PartialEq)]
pub struct RgbHistogram {
    pub red: [f32; 256],
    pub green: [f32; 256],
    pub blue: [f32; 256],
}

impl RgbHistogram {
    pub fn empty() -> Self {
        Self {
            red: [0.0; 256],
            green: [0.0; 256],
            blue: [0.0; 256],
        }
    }
}

/// `rgba` 是行优先的预乘 R、G、B、A。宽或高为 0，或字节不够，返回全零。
pub fn compute_histogram(rgba: &[u8], width: u32, height: u32) -> RgbHistogram {
    let pixels = (width as usize).checked_mul(height as usize).unwrap_or(0);
    let bytes = pixels.checked_mul(4).unwrap_or(0);
    if width == 0 || height == 0 || bytes == 0 || rgba.len() < bytes {
        return RgbHistogram::empty();
    }

    let mut red = [0u32; 256];
    let mut green = [0u32; 256];
    let mut blue = [0u32; 256];
    for pixel in 0..pixels {
        let index = pixel * 4;
        let alpha = rgba[index + 3] as u32;
        if alpha == 0 {
            continue;
        }
        let (r, g, b) = if alpha == 255 {
            (
                rgba[index] as u32,
                rgba[index + 1] as u32,
                rgba[index + 2] as u32,
            )
        } else {
            (
                (rgba[index] as u32 * 255 / alpha).min(255),
                (rgba[index + 1] as u32 * 255 / alpha).min(255),
                (rgba[index + 2] as u32 * 255 / alpha).min(255),
            )
        };
        red[r as usize] += 1;
        green[g as usize] += 1;
        blue[b as usize] += 1;
    }

    let smoothed_red = smooth(&red);
    let smoothed_green = smooth(&green);
    let smoothed_blue = smooth(&blue);
    let scale = normalization([&smoothed_red, &smoothed_green, &smoothed_blue]);
    RgbHistogram {
        red: normalize(&smoothed_red, scale),
        green: normalize(&smoothed_green, scale),
        blue: normalize(&smoothed_blue, scale),
    }
}

fn smooth(counts: &[u32; 256]) -> [f32; 256] {
    let mut result = [0.0; 256];
    for index in 0usize..256 {
        let previous = counts[index.saturating_sub(1)] as u64;
        let center = counts[index] as u64;
        let next = counts[(index + 1).min(255)] as u64;
        result[index] = (previous + center * 2 + next) as f32 / 4.0;
    }
    result
}

fn normalization(channels: [&[f32; 256]; 3]) -> f32 {
    let mut values = Vec::new();
    for channel in channels {
        values.extend(channel.iter().copied().filter(|value| *value > 0.0));
    }
    if values.is_empty() {
        return 1.0;
    }
    values.sort_by(|left, right| left.partial_cmp(right).expect("histogram bins are finite"));
    let position = ((values.len() - 1) as f64 * 0.985) as usize;
    let index = position.min(values.len() - 1);
    values[index].max(1.0)
}

fn normalize(values: &[f32; 256], scale: f32) -> [f32; 256] {
    let mut out = [0.0; 256];
    for index in 0..256 {
        out[index] = (values[index] / scale).clamp(0.0, 1.0);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_only(channel: &[f32; 256], expected: &[(usize, f32)]) {
        for index in 0..256 {
            let want = expected
                .iter()
                .find(|(bin, _)| *bin == index)
                .map(|(_, value)| *value)
                .unwrap_or(0.0);
            assert_eq!(channel[index], want, "bin {index}");
        }
    }

    #[test]
    fn known_pixels_match_smooth_percentile_and_clamp() {
        // 1×2。第二格半透明红反预乘后是 255,0,0。
        // 大于 0 的平滑值排序后，98.5% 落在 0.75，尺度被抬到 1。
        // 红 255 箱平滑是 1.5，除以 1 再夹到 1。按最大值 1.5 归一会得到 1/3，这里不是。
        let row = [
            255, 255, 255, 255, //
            128, 0, 0, 128,
        ];
        let row = compute_histogram(&row, 1, 2);
        assert_only(&row.red, &[(254, 0.5), (255, 1.0)]);
        assert_only(&row.green, &[(0, 0.75), (1, 0.25), (254, 0.25), (255, 0.75)]);
        assert_only(&row.blue, &[(0, 0.75), (1, 0.25), (254, 0.25), (255, 0.75)]);

        // 2×2 全白。分位取到 3，尺度是 3 而不是 1。254 箱是 1/3，255 箱是 1。
        let white = [255u8, 255, 255, 255].repeat(4);
        let white = compute_histogram(&white, 2, 2);
        let third = 1.0f32 / 3.0;
        assert_only(&white.red, &[(254, third), (255, 1.0)]);
        assert_only(&white.green, &[(254, third), (255, 1.0)]);
        assert_only(&white.blue, &[(254, third), (255, 1.0)]);

        let skipped = compute_histogram(&[10, 20, 30, 0], 1, 1);
        assert_eq!(skipped, RgbHistogram::empty());
        let empty = compute_histogram(&[], 0, 0);
        assert!(empty.red.iter().all(|value| *value == 0.0));
        assert_eq!(empty.red.len(), 256);
        assert_eq!(compute_histogram(&[1, 2, 3], 2, 2), RgbHistogram::empty());
        assert_eq!(HISTOGRAM_BOX_WIDTH, 138.0);
        assert_eq!(HISTOGRAM_BOX_HEIGHT, 84.0);
    }
}
