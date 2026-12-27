// version: 1.0
// author: wilbur
// decription: 正常组与相似组的布局数字

//! 正常组横条和相似组三图拼贴的数字。对齐当前视图，不用框架方案里过时的半宽三列。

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
}
