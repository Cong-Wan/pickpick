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
    ReviewKeyDecision, Route,
};
pub use layout::{
    normal_card_columns, normal_card_height, similar_three_right_column_width,
};
pub use pairing::{pair_file_names, FileClass, LogicalPhoto, PairResult, PairWarning};
pub use recycle::{
    preflight_link_counts, recycle_operation_flags_valid, HardLinkAmbiguity, FOF_ALLOWUNDO,
    FOF_NOCONFIRMATION, FOF_SILENT, RECYCLE_DELETE_FLAGS,
};
