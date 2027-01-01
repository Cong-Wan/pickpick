// version: 1.1
// author: wilbur
// decription: 选片会话、分析历史与分组校验模型入口

//! 选片会话里与平台无关的模型。
//!
//! 对应方案的纯会话契约：照片模型、选片事务、分组校验、路由标识。
//! 不链接 GPU，不读文件，不创建窗口。

#![forbid(unsafe_code)]

mod grouping_validate;
mod histogram;
mod history;
mod ids;
mod models;
mod partition;
mod review;
mod route;
mod trash_map;
mod validate;

pub use grouping_validate::{publish_if_valid, validate_request, validate_snapshot};
pub use histogram::{compute_histogram, RgbHistogram, HISTOGRAM_BOX_HEIGHT, HISTOGRAM_BOX_WIDTH};
pub use history::{HistoryEntry, HistoryFile, HistoryPhotoProgress, HistoryProgressRecord, HistorySnapshotRecord};
pub use ids::{
    library_id, normalize_relative_path, photo_id, selection_group_id, stable_group_id, SessionId,
};
pub use models::*;
pub use partition::*;
pub use review::{
    apply_with_viewer, correct_viewer, decision_for_side_delete, set_favorites_only, show_auto_kept_hint,
    sync_viewer, toggle_like_with_viewer, undo_with_viewer, viewer_position, ApplyOutcome, Decision,
    Disposition, GroupKind, GroupReviewState, KeepBothPrompt, PhotoReviewState, ReviewBook, ReviewChange,
    ReviewCounts, ReviewGroup, ReviewStep, ViewerState,
};
pub use route::*;
pub use trash_map::{
    build_trash_publish, build_trash_restore, TrashPublishInput, TrashPublishPlan, TrashPublished, TrashRestoreInput,
    TrashRestorePlan, TrashRestorePublished, TrashSourceChange,
};
pub use validate::{validate_grouping, DraftDay, DraftGroup};
