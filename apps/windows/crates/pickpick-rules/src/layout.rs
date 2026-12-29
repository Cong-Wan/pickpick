// version: 1.0
// author: wilbur
// decription: 正常组与相似组的布局数字

//! 日期页、正常组横条和相似组拼贴的数字。对齐当前 `libraryView`、
//! `normalCardLayout`、`groupCardView`，不用框架方案里过时的半宽三列。
//!
//! 直方图锚在画布左上角，再留 12。不跟图像变换后的左上角，也不跟窗口左上角。
//! 这是 `photoCanvas.swift` 里 overlay 的 `topLeading`。

pub fn normal_card_columns(card_width: f64, member_count: usize) -> usize {
    if member_count == 0 {
        return 0;
    }
    let target = if !card_width.is_finite() || card_width <= 0.0 {
        1
    } else {
        let rounded = (card_width / 120.0).round();
        if !rounded.is_finite() {
            1
        } else {
            rounded.clamp(1.0, 8.0) as usize
        }
    };
    target.min(member_count)
}

pub fn normal_card_height(window_height: f64) -> f64 {
    let proposed = if window_height.is_finite() {
        window_height * 0.15
    } else {
        106.0
    };
    proposed.clamp(106.0, 150.0)
}

/// 三张拼贴的右列宽。左列占 `width - 2 - right`，间距 2。
pub fn similar_three_right_column_width(width: f64) -> f64 {
    (width - 2.0) / 3.0
}

pub const LIBRARY_SIDEBAR_REGULAR: f64 = 232.0;
pub const LIBRARY_SIDEBAR_NARROW: f64 = 185.0;
pub const LIBRARY_CONTENT_MAX_WIDTH: f64 = 1140.0;
pub const LIBRARY_COVER_REGULAR: f64 = 46.0;
pub const LIBRARY_COVER_NARROW: f64 = 36.0;
pub const SIMILAR_GRID_MIN_REGULAR: f64 = 312.0;
pub const SIMILAR_GRID_MIN_NARROW: f64 = 255.0;
pub const SIMILAR_GRID_GAP_REGULAR: f64 = 18.0;
pub const SIMILAR_GRID_GAP_NARROW: f64 = 12.0;
pub const SIMILAR_SINGLE_CARD_MAX: f64 = 520.0;
pub const CARD_GAP: f64 = 2.0;
pub const SIMILAR_COLLAGE_MIN_HEIGHT: f64 = 150.0;
pub const SIMILAR_COLLAGE_MAX_HEIGHT: f64 = 208.0;
pub const HISTOGRAM_CANVAS_MARGIN: f64 = 12.0;

pub fn library_is_narrow(window_width: f64) -> bool {
    window_width <= 960.0
}

pub fn library_sidebar_width(narrow: bool) -> f64 {
    if narrow {
        LIBRARY_SIDEBAR_NARROW
    } else {
        LIBRARY_SIDEBAR_REGULAR
    }
}

pub fn library_pane_padding(window_width: f64, narrow: bool) -> f64 {
    if narrow {
        22.0
    } else {
        let proposed = if window_width.is_finite() {
            window_width * 0.034
        } else {
            26.0
        };
        proposed.clamp(26.0, 58.0)
    }
}

pub fn library_content_width(window_width: f64) -> f64 {
    let narrow = library_is_narrow(window_width);
    let sidebar = library_sidebar_width(narrow);
    let padding = library_pane_padding(window_width, narrow);
    let available = window_width - sidebar - padding * 2.0;
    if !available.is_finite() {
        return 0.0;
    }
    available.min(LIBRARY_CONTENT_MAX_WIDTH)
}

pub fn library_cover_side(narrow: bool) -> f64 {
    if narrow {
        LIBRARY_COVER_NARROW
    } else {
        LIBRARY_COVER_REGULAR
    }
}

pub fn similar_grid_gap(narrow: bool) -> f64 {
    if narrow {
        SIMILAR_GRID_GAP_NARROW
    } else {
        SIMILAR_GRID_GAP_REGULAR
    }
}

pub fn similar_grid_min_column(narrow: bool) -> f64 {
    if narrow {
        SIMILAR_GRID_MIN_NARROW
    } else {
        SIMILAR_GRID_MIN_REGULAR
    }
}

pub fn similar_grid_columns(content_width: f64, narrow: bool) -> usize {
    let gap = similar_grid_gap(narrow);
    let min_column = similar_grid_min_column(narrow);
    let ratio = (content_width + gap) / (min_column + gap);
    if !ratio.is_finite() || ratio < 1.0 {
        1
    } else {
        ratio as usize
    }
}

/// 只有一张相似组卡片时，宽度是内容宽和 520 里较小的那个，不用轨道宽。
pub fn similar_card_width(content_width: f64, group_count: usize, narrow: bool) -> f64 {
    if group_count == 0 || !content_width.is_finite() {
        return 0.0;
    }
    if group_count == 1 {
        return content_width.min(SIMILAR_SINGLE_CARD_MAX);
    }
    let columns = similar_grid_columns(content_width, narrow).min(group_count).max(1);
    let gap = similar_grid_gap(narrow);
    if columns == 1 {
        content_width
    } else {
        (content_width - gap * (columns as f64 - 1.0)) / columns as f64
    }
}

pub fn similar_collage_height(window_height: f64) -> f64 {
    let proposed = if window_height.is_finite() {
        window_height * 0.21
    } else {
        SIMILAR_COLLAGE_MIN_HEIGHT
    };
    proposed.clamp(SIMILAR_COLLAGE_MIN_HEIGHT, SIMILAR_COLLAGE_MAX_HEIGHT)
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SimilarCollageLayout {
    pub height: f64,
    pub gap: f64,
    pub stacked: bool,
    pub left_width: f64,
    pub right_width: f64,
    pub right_cell_height: f64,
    pub equal_cell_width: f64,
}

pub fn similar_collage_layout(card_width: f64, window_height: f64, image_count: usize) -> SimilarCollageLayout {
    let height = similar_collage_height(window_height);
    let right_width = similar_three_right_column_width(card_width);
    let gaps = CARD_GAP * image_count.saturating_sub(1) as f64;
    let equal_cell_width = (card_width - gaps) / image_count.max(1) as f64;
    SimilarCollageLayout {
        height,
        gap: CARD_GAP,
        stacked: image_count >= 3,
        left_width: card_width - CARD_GAP - right_width,
        right_width,
        right_cell_height: (height - CARD_GAP) / 2.0,
        equal_cell_width,
    }
}

pub fn normal_card_sample_ids(member_ids: &[String], column_count: usize) -> Vec<String> {
    if column_count == 0 || member_ids.is_empty() {
        return Vec::new();
    }
    let count = column_count.min(member_ids.len());
    if count == 1 {
        return vec![member_ids[0].clone()];
    }
    let last = member_ids.len() - 1;
    (0..count)
        .map(|index| {
            let position = index as f64 * last as f64 / (count - 1) as f64;
            member_ids[position.round() as usize].clone()
        })
        .collect()
}

pub fn normal_card_cell_widths(card_width: f64, column_count: usize, scale: f64) -> Vec<f64> {
    if column_count == 0 {
        return Vec::new();
    }
    let width = if card_width.is_finite() {
        card_width.max(0.0)
    } else {
        0.0
    };
    if column_count == 1 {
        return vec![width];
    }
    let total_gap = CARD_GAP * (column_count - 1) as f64;
    if width <= total_gap {
        let each = ((width - total_gap) / column_count as f64).max(0.0);
        return vec![each; column_count];
    }
    let valid_scale = if scale.is_finite() && scale > 0.0 { scale } else { 1.0 };
    let cell = (width - total_gap) / column_count as f64;
    let step = cell + CARD_GAP;
    let aligned = |value: f64| (value * valid_scale).round() / valid_scale;
    let mut widths = Vec::with_capacity(column_count);
    let mut previous_edge = 0.0;
    for index in 1..column_count {
        let edge = aligned(index as f64 * step).min(width);
        widths.push((edge - previous_edge - CARD_GAP).max(0.0));
        previous_edge = edge;
    }
    widths.push((width - previous_edge).max(0.0));
    widths
}

pub fn normal_card_uses_sparse_fill(cell_width: f64, cell_height: f64, image_aspect: f64) -> bool {
    if cell_width <= 0.0 || cell_height <= 0.0 || !image_aspect.is_finite() || image_aspect <= 0.0 {
        return false;
    }
    let cell_aspect = cell_width / cell_height;
    if cell_aspect <= 1.5 {
        return false;
    }
    let visible = (cell_aspect / image_aspect).min(image_aspect / cell_aspect);
    visible < 0.8
}

/// 画布左上角加上边距。`canvas_x` / `canvas_y` 是画布原点，不是窗口原点。
pub fn histogram_anchor(canvas_x: f64, canvas_y: f64) -> (f64, f64) {
    (
        canvas_x + HISTOGRAM_CANVAS_MARGIN,
        canvas_y + HISTOGRAM_CANVAS_MARGIN,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn width_960_columns_height_and_right_column() {
        assert_eq!(normal_card_columns(960.0, 10), 8);
        assert_eq!(normal_card_columns(960.0, 3), 3);
        assert_eq!(normal_card_columns(960.0, 1), 1);
        assert_eq!(normal_card_columns(960.0, 0), 0);
        assert_eq!(normal_card_columns(180.0, 8), 2);
        assert_eq!(normal_card_columns(2_000.0, 20), 8);

        let height = normal_card_height(960.0);
        assert_eq!(height, 960.0 * 0.15);
        assert!(height > 106.0 && height < 150.0);
        assert_eq!(normal_card_height(10.0), 106.0);
        assert_eq!(normal_card_height(10_000.0), 150.0);
        assert_eq!(normal_card_height(f64::NAN), 106.0);

        let right = similar_three_right_column_width(960.0);
        assert_eq!(right, (960.0 - 2.0) / 3.0);
        assert!(right > 319.0 && right < 320.0);
    }

    #[test]
    fn library_similar_and_histogram_use_current_view_numbers() {
        assert!(!library_is_narrow(1360.0));
        assert!(library_is_narrow(960.0));
        assert_eq!(library_sidebar_width(false), 232.0);
        assert_eq!(library_sidebar_width(true), 185.0);
        assert_eq!(library_cover_side(false), 46.0);
        assert_eq!(library_cover_side(true), 36.0);
        assert_eq!(similar_grid_min_column(false), 312.0);
        assert_eq!(similar_grid_min_column(true), 255.0);
        assert_eq!(similar_grid_gap(false), 18.0);
        assert_eq!(similar_grid_gap(true), 12.0);

        let wide = library_content_width(1360.0);
        assert!(wide <= 1140.0);
        let padding = library_pane_padding(1360.0, false);
        assert!(padding >= 26.0 && padding <= 58.0);
        assert_eq!(wide, (1360.0 - 232.0 - padding * 2.0).min(1140.0));
        assert_eq!(library_content_width(960.0), 960.0 - 185.0 - 44.0);

        let content = library_content_width(1360.0);
        assert_eq!(similar_card_width(content, 1, false), content.min(520.0));
        assert!(similar_card_width(800.0, 1, false) <= 520.0);

        assert_eq!(similar_collage_height(860.0), 860.0 * 0.21);
        assert_eq!(similar_collage_height(2_000.0), 208.0);
        assert_eq!(similar_collage_height(100.0), 150.0);
        let stacked = similar_collage_layout(312.0, 860.0, 3);
        assert!(stacked.stacked);
        assert_eq!(stacked.right_width, (312.0 - 2.0) / 3.0);
        assert_eq!(stacked.left_width, 312.0 - 2.0 - stacked.right_width);
        assert_eq!(stacked.gap, 2.0);
        let pair = similar_collage_layout(312.0, 860.0, 2);
        assert!(!pair.stacked);
        assert_eq!(pair.equal_cell_width, (312.0 - 2.0) / 2.0);

        let members: Vec<String> = ["a", "b", "c", "d", "e"].into_iter().map(str::to_string).collect();
        assert_eq!(
            normal_card_sample_ids(&members, 3),
            vec!["a".to_string(), "c".to_string(), "e".to_string()]
        );
        assert_eq!(normal_card_sample_ids(&members, 1), vec!["a".to_string()]);
        let widths = normal_card_cell_widths(302.0, 3, 2.0);
        assert_eq!(widths.len(), 3);
        assert!((widths[0] - 99.5).abs() < 1e-9);
        assert!((widths[1] - 99.0).abs() < 1e-9);
        assert!((widths[2] - 99.5).abs() < 1e-9);
        assert!(!normal_card_uses_sparse_fill(200.0, 100.0, 2.0));
        assert!(normal_card_uses_sparse_fill(200.0, 100.0, 4.0));
        assert!(!normal_card_uses_sparse_fill(150.0, 100.0, 4.0));

        assert_eq!(histogram_anchor(0.0, 0.0), (12.0, 12.0));
        assert_eq!(histogram_anchor(10.0, 20.0), (22.0, 32.0));
        assert_eq!(HISTOGRAM_CANVAS_MARGIN, 12.0);
    }
}
