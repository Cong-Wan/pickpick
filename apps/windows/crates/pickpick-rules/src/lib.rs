// version: 1.0
// author: wilbur
// decription: 平台无关产品规则入口

//! 平台无关的产品规则。
//!
//! 这里不调用 Win32。扫描句柄、回收站和窗口留到后续期。

#![forbid(unsafe_code)]

mod budget;
mod config;
mod error;
mod input;
mod layout;
mod pairing;
mod recycle;

pub use budget::BudgetLimits;
pub use config::{core_default, parse_candidate_mode, AnalysisConfig, RetrievalMode};
pub use error::{adjust_fatal, BridgeCode};
pub use input::{
    map_blank_click, map_key, DialogKind, InputAction, InputContext, LogicalKey, Modifiers,
    PressCommit, PressContext, ReviewKeyDecision, Route, TemplateSide,
};
pub use layout::{
    histogram_anchor, library_content_width, library_cover_side, library_is_narrow, library_pane_padding,
    library_sidebar_width, normal_card_cell_widths, normal_card_columns, normal_card_height,
    normal_card_sample_ids, normal_card_uses_sparse_fill, similar_card_width, similar_collage_height,
    similar_collage_layout, similar_grid_columns, similar_grid_gap, similar_grid_min_column,
    similar_three_right_column_width, SimilarCollageLayout, HISTOGRAM_CANVAS_MARGIN,
    LIBRARY_CONTENT_MAX_WIDTH, SIMILAR_SINGLE_CARD_MAX,
};
pub use pairing::{file_class, pair_file_names, FileClass, LogicalPhoto, PairResult, PairWarning};
pub use recycle::{
    pre_delete_declares_recycle, preflight_link_counts, recycle_operation_flags_valid, sink_observation_acceptable,
    HardLinkAmbiguity, FOF_ALLOWUNDO, FOF_FILESONLY, FOF_NOCONFIRMATION, FOF_NOERRORUI, FOF_NORECURSION,
    FOF_RENAMEONCOLLISION, FOF_SILENT, FOF_WANTNUKEWARNING, FOFX_EARLYFAILURE, FOFX_RECYCLEONDELETE,
    RECYCLE_DELETE_FLAGS, TSF_DELETE_RECYCLE_IF_POSSIBLE, COPYENGINE_S_DONT_PROCESS_CHILDREN, post_delete_succeeded,
};
