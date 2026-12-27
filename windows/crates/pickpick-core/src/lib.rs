// version: 1.0
// author: wilbur
// decription: 选片会话纯模型入口

//! 选片会话里与平台无关的模型。
//!
//! 对应方案 P2：事务、直方图、身份和发布前的最小分组校验。
//! 不链接 GPU，不读文件，不创建窗口。

#![forbid(unsafe_code)]

mod histogram;
mod ids;
mod review;
mod validate;

pub use histogram::{compute_histogram, RgbHistogram, HISTOGRAM_BOX_HEIGHT, HISTOGRAM_BOX_WIDTH};
pub use ids::{library_id, normalize_relative_path, photo_id};
pub use review::{
    decision_for_side_delete, show_auto_kept_hint, ApplyOutcome, Decision, Disposition, GroupKind,
    GroupReviewState, KeepBothPrompt, PhotoReviewState, ReviewBook, ReviewChange, ReviewCounts,
    ReviewGroup, ReviewStep,
};
pub use validate::{validate_grouping, DraftDay, DraftGroup};
