// version: 1.2
// author: wilbur
// decription: Windows 图库扫描、分析历史、拍摄时间、回收站与原件恢复

//! 顶层扫描、7 级拍摄时间和回收站。
//!
//! 对话框是可替换的函数，单测不调用系统窗口。
//! 真实回收只处理同卷副本，见 `protect`。`shell_recycle_move` 拒绝直接删除原路径。

mod dialog;
mod failure;
mod history;
mod identity;
mod protect;
mod scan;
mod shell_trash;
mod time;
mod trash;

pub use dialog::{pick_folder, system_folder_dialog, FolderPicker};
pub use failure::{ChangeScope, InputChange, PlatformError};
pub use history::{
    historyDir, loadHistoryIndex, loadProgressHistory, loadSnapshotHistory, localTimeLabel, manifestFingerprint,
    rememberAnalysis, storeProgressHistory, storeSnapshotHistory,
};
pub use identity::{content_version, file_version, DirectoryIdentity, FileIdentity};
pub use scan::{
    classify_entry, import_folder, probe_image_child, probe_trash_child, refresh_directory, scan_directory, verify_against, verify_library,
    scan_directory_with_progress, verify_library_with_progress,
    EntryClass, ObservedSource, ScanOptions, ScannedLibrary, TrackedSource,
};
pub use protect::{
    confirm_notice, index_dir, new_token, next_staged_restore, open_recorded_dir, planned_protect_dir, reconcile_lines, refuse_if_space_short,
    recovery, Recovery, restore_next_staged, restore_one, run, run_cancellable, ProtectFileReport, ProtectReport, ProtectRequest, ProtectTarget,
    StopAfter,
};
pub use shell_trash::{restore_block_reason, shell_delete_flags, shell_recycle_move, shell_restore_recorded};
pub use time::{read_source_clock, resolve_capture_time, ImportZone, SourceClock, WallStamp};
pub use trash::{
    execute_recycle, fake_recycle_move, TrashExecution, TrashFileOutcome, TrashMove, TrashMoveEffect, TrashObservation,
    TrashRoot, TrashTarget, CALLS_IFILE_OPERATION,
};
