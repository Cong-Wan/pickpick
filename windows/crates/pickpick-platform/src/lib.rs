// version: 1.0
// author: wilbur
// decription: Windows 扫描、拍摄时间与回收站

//! 顶层扫描、7 级拍摄时间和回收站。
//!
//! 对话框是可替换的函数，单测不调用系统窗口。
//! `execute_recycle` 仍由调用方传入移动函数。`shell_recycle_move` 才调用 `IFileOperation`。

mod dialog;
mod failure;
mod identity;
mod scan;
mod shell_trash;
mod time;
mod trash;

pub use dialog::{pick_folder, system_folder_dialog, FolderPicker};
pub use failure::{ChangeScope, InputChange, PlatformError};
pub use identity::{content_version, file_version, DirectoryIdentity, FileIdentity};
pub use scan::{
    classify_entry, import_folder, probe_trash_child, refresh_directory, scan_directory, verify_against, verify_library,
    EntryClass, ObservedSource, ScanOptions, ScannedLibrary, TrackedSource,
};
pub use shell_trash::{restore_block_reason, shell_delete_flags, shell_recycle_move, shell_restore_recorded};
pub use time::{read_source_clock, resolve_capture_time, ImportZone, SourceClock, WallStamp};
pub use trash::{
    execute_recycle, fake_recycle_move, TrashExecution, TrashFileOutcome, TrashMove, TrashMoveEffect, TrashObservation,
    TrashRoot, TrashTarget, CALLS_IFILE_OPERATION,
};
