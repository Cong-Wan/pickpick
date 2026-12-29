// version: 1.0
// author: wilbur
// decription: 待删除清单、废纸篓阶段与逐文件结果

//! 对齐 `trashModels.swift` 的数据，不调用回收站。
//!
//! 弹窗四个阶段是清单、确认、执行、结果。操作阶段另外还有收尾和放回，
//! 那两步不是路由弹窗。

use std::collections::BTreeSet;

use crate::ids::SessionId;
use crate::models::grouping::GroupingSnapshot;
use crate::models::photo::{AcceptedLibrary, PhotoAsset, RootIdentity, SourceFile};
use crate::review::{PhotoReviewState, ReviewBook};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrashDialogContext {
    pub manifest_id: SessionId,
    pub operation_id: SessionId,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashCandidate {
    pub photo_id: String,
    pub group_id: String,
    pub group_title: String,
    pub photo: PhotoAsset,
    pub files: Vec<SourceFile>,
    pub expected_state: PhotoReviewState,
    pub is_conflict: bool,
    pub is_residual: bool,
}

impl TrashCandidate {
    pub fn file_count(&self) -> usize {
        self.files.len()
    }

    pub fn is_paired(&self) -> bool {
        self.files.len() > 1
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashGroupEntry {
    pub id: String,
    pub kind: crate::review::GroupKind,
    pub title: String,
    pub completed: bool,
    pub photo_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashManifest {
    pub id: SessionId,
    pub operation_id: SessionId,
    pub library_id: String,
    pub root: RootIdentity,
    pub manifest_revision: SessionId,
    pub day_key: String,
    pub directory_path: String,
    pub directory_name: String,
    pub groups: Vec<TrashGroupEntry>,
    pub candidates: Vec<TrashCandidate>,
    pub conflicts: Vec<TrashCandidate>,
    pub candidate_order: Vec<String>,
    pub selectable_ids: BTreeSet<String>,
}

impl TrashManifest {
    pub fn all_candidates(&self) -> Vec<&TrashCandidate> {
        self.candidates.iter().chain(self.conflicts.iter()).collect()
    }

    pub fn candidate(&self, photo_id: &str) -> Option<&TrashCandidate> {
        self.candidates
            .iter()
            .chain(self.conflicts.iter())
            .find(|candidate| candidate.photo_id == photo_id)
    }

    pub fn candidate_in_group(&self, group_id: &str, photo_id: &str) -> Option<&TrashCandidate> {
        self.candidates
            .iter()
            .find(|candidate| candidate.group_id == group_id && candidate.photo_id == photo_id)
    }

    pub fn selected_file_count(&self, selected: &BTreeSet<String>) -> usize {
        selected.iter().fold(0, |count, id| {
            count + self.candidate(id).map(TrashCandidate::file_count).unwrap_or(0)
        })
    }

    /// 只返回清单里可勾选的候选，按当日顺序。喜欢且待删除的冲突项不在这里。
    pub fn selected_candidates(&self, selected: &BTreeSet<String>) -> Vec<&TrashCandidate> {
        self.candidate_order
            .iter()
            .filter_map(|id| {
                if !selected.contains(id) {
                    return None;
                }
                self.candidates.iter().find(|candidate| candidate.photo_id == *id)
            })
            .collect()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrashPhase {
    Manifest,
    Confirm,
    Executing,
    Finalizing,
    Restoring,
    Result,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashProgressState {
    pub title: String,
    pub detail: String,
    pub completed_files: i32,
    pub total_files: i32,
    pub fraction: Option<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashOperationState {
    pub manifest: TrashManifest,
    pub selected_ids: BTreeSet<String>,
    pub phase: TrashPhase,
    pub result: Option<TrashResult>,
    pub progress: Option<TrashProgressState>,
    pub restore_progress: Option<TrashProgressState>,
    pub restore_result: Option<TrashRestoreResult>,
    pub termination_requested: bool,
    pub started_operation: bool,
    pub pre_delete_library: Option<AcceptedLibrary>,
    pub pre_delete_snapshot: Option<GroupingSnapshot>,
    pub pre_delete_reviews: Option<ReviewBook>,
    pub pre_delete_photos_by_id: Vec<(String, PhotoAsset)>,
    pub pre_delete_residual_photo_ids: BTreeSet<String>,
    pub pre_delete_grouping_note: Option<String>,
    pub pre_delete_selected_day_key: Option<String>,
    pub pre_delete_selected_group_id: Option<String>,
}

impl TrashOperationState {
    pub fn blocks_image_requests(&self) -> bool {
        matches!(
            self.phase,
            TrashPhase::Executing | TrashPhase::Finalizing | TrashPhase::Restoring
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrashFileStatus {
    Moved {
        result_path: Option<String>,
        target_available: bool,
    },
    Unprocessed {
        reason: String,
    },
    Failed {
        message: String,
    },
    NeedsVerification {
        message: String,
    },
}

impl TrashFileStatus {
    pub fn is_moved(&self) -> bool {
        matches!(self, Self::Moved { .. })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashFileResult {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub status: TrashFileStatus,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrashPublishStatus {
    NotNeeded,
    DeferredForTermination,
    Published {
        new_revision: SessionId,
        remaining_photos: i32,
        reused_grouping: bool,
        requires_review: bool,
        residual_count: i32,
        empty_library: bool,
    },
    Failed {
        message: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashResult {
    pub operation_id: SessionId,
    pub manifest_id: SessionId,
    pub library_id: String,
    pub day_key: String,
    pub directory_path: String,
    pub files: Vec<TrashFileResult>,
    pub preflight_failure: Option<String>,
    pub stopped_for_termination: bool,
    pub publish: TrashPublishStatus,
    pub guidance: Vec<String>,
}

impl TrashResult {
    pub fn moved_files(&self) -> Vec<&TrashFileResult> {
        self.files.iter().filter(|file| file.status.is_moved()).collect()
    }

    pub fn unprocessed_files(&self) -> Vec<&TrashFileResult> {
        self.files
            .iter()
            .filter(|file| matches!(file.status, TrashFileStatus::Unprocessed { .. }))
            .collect()
    }

    pub fn failed_files(&self) -> Vec<&TrashFileResult> {
        self.files
            .iter()
            .filter(|file| matches!(file.status, TrashFileStatus::Failed { .. }))
            .collect()
    }

    pub fn verification_files(&self) -> Vec<&TrashFileResult> {
        self.files
            .iter()
            .filter(|file| matches!(file.status, TrashFileStatus::NeedsVerification { .. }))
            .collect()
    }

    pub fn requires_review(&self) -> bool {
        if !self.verification_files().is_empty() || self.preflight_failure.is_some() {
            return true;
        }
        match &self.publish {
            TrashPublishStatus::Published { requires_review, .. } => *requires_review,
            TrashPublishStatus::Failed { .. } => true,
            TrashPublishStatus::NotNeeded | TrashPublishStatus::DeferredForTermination => false,
        }
    }

    pub fn residual_count(&self) -> i32 {
        if let TrashPublishStatus::Published { residual_count, .. } = &self.publish {
            *residual_count
        } else {
            0
        }
    }

    pub fn empty_library(&self) -> bool {
        if let TrashPublishStatus::Published { empty_library, .. } = &self.publish {
            *empty_library
        } else {
            false
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrashRestoreFileStatus {
    Restored,
    Skipped { reason: String },
    Failed { message: String },
}

impl TrashRestoreFileStatus {
    pub fn is_restored(&self) -> bool {
        matches!(self, Self::Restored)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashRestoreFileResult {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub status: TrashRestoreFileStatus,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashRestoreResult {
    pub files: Vec<TrashRestoreFileResult>,
    pub library_updated: bool,
    pub message: String,
}

impl TrashRestoreResult {
    pub fn restored_files(&self) -> Vec<&TrashRestoreFileResult> {
        self.files.iter().filter(|file| file.status.is_restored()).collect()
    }

    pub fn skipped_files(&self) -> Vec<&TrashRestoreFileResult> {
        self.files
            .iter()
            .filter(|file| matches!(file.status, TrashRestoreFileStatus::Skipped { .. }))
            .collect()
    }

    pub fn failed_files(&self) -> Vec<&TrashRestoreFileResult> {
        self.files
            .iter()
            .filter(|file| matches!(file.status, TrashRestoreFileStatus::Failed { .. }))
            .collect()
    }

    pub fn pending_files(&self) -> Vec<&TrashRestoreFileResult> {
        self.files
            .iter()
            .filter(|file| !matches!(file.status, TrashRestoreFileStatus::Skipped { .. }) && !file.status.is_restored())
            .collect()
    }

    pub fn all_restored(&self) -> bool {
        !self.files.is_empty() && self.files.iter().all(|file| file.status.is_restored())
    }
}

/// 清单勾选批量取消时要核对的弹窗和图库修订。对不上就整批不动。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrashMarkContext {
    pub phase: TrashPhase,
    pub dialog_manifest_id: SessionId,
    pub dialog_operation_id: SessionId,
    pub library_revision: SessionId,
}

/// 只取消清单里勾选的、且仍是待删除的照片。喜欢且待删除的冲突项不在候选里。
/// 不改喜欢，也不增加喜欢修订号。没有可取消的项时返回 `None`，本子保持原样。
pub fn clear_checked_delete_marks(
    book: &mut ReviewBook,
    manifest: &TrashManifest,
    selected: &BTreeSet<String>,
    context: &TrashMarkContext,
) -> Option<usize> {
    if context.phase != TrashPhase::Manifest
        || context.dialog_manifest_id != manifest.id
        || context.dialog_operation_id != manifest.operation_id
        || context.library_revision != manifest.manifest_revision
    {
        return None;
    }
    let chosen = manifest.selected_candidates(selected);
    if chosen.is_empty() {
        return None;
    }
    let mut cleared = 0;
    for candidate in chosen {
        if book.clear_delete_mark(&candidate.photo_id) {
            cleared += 1;
        }
    }
    if cleared == 0 {
        None
    } else {
        Some(cleared)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::photo::{CaptureTime, FileKind, FileVersion};
    use crate::review::Disposition;

    fn version() -> FileVersion {
        FileVersion {
            device: 1,
            inode: 2,
            file_type: 0,
            byte_size: 10,
            modified: None,
            changed: None,
        }
    }

    fn file(name: &str) -> SourceFile {
        SourceFile {
            path: format!("C:/{name}"),
            relative_name: name.to_string(),
            kind: FileKind::Jpeg,
            version: version(),
            content_version: 1,
            pixel_width: 10,
            pixel_height: 8,
            exif_orientation: 1,
        }
    }

    fn photo(id: &str) -> PhotoAsset {
        PhotoAsset {
            id: id.to_string(),
            library_id: "lib".to_string(),
            display_name: id.to_string(),
            files: vec![file(id)],
            captured: CaptureTime::missing(),
            sample: None,
        }
    }

    fn candidate(id: &str, conflict: bool) -> TrashCandidate {
        let asset = photo(id);
        TrashCandidate {
            photo_id: id.to_string(),
            group_id: "g".to_string(),
            group_title: "正常照片".to_string(),
            files: asset.files.clone(),
            photo: asset,
            expected_state: PhotoReviewState {
                disposition: Disposition::Deleted,
                liked: conflict,
                like_revision: 2,
                rotation: 0,
            },
            is_conflict: conflict,
            is_residual: false,
        }
    }

    fn manifest() -> TrashManifest {
        let selectable = candidate("4142", false);
        let other = candidate("4145", false);
        let conflict = candidate("4146", true);
        let mut selectable_ids = BTreeSet::new();
        selectable_ids.insert(selectable.photo_id.clone());
        selectable_ids.insert(other.photo_id.clone());
        TrashManifest {
            id: SessionId(8),
            operation_id: SessionId(9),
            library_id: "lib".to_string(),
            root: RootIdentity {
                path: "C:/trip".to_string(),
                device: 1,
                inode: 2,
            },
            manifest_revision: SessionId(3),
            day_key: "2024-06-18".to_string(),
            directory_path: "C:/trip".to_string(),
            directory_name: "trip".to_string(),
            groups: vec![],
            candidates: vec![selectable, other],
            conflicts: vec![conflict],
            candidate_order: vec!["4142".to_string(), "4146".to_string(), "4145".to_string()],
            selectable_ids,
        }
    }

    fn context() -> TrashMarkContext {
        TrashMarkContext {
            phase: TrashPhase::Manifest,
            dialog_manifest_id: SessionId(8),
            dialog_operation_id: SessionId(9),
            library_revision: SessionId(3),
        }
    }

    fn mark_deleted(book: &mut ReviewBook, id: &str, like_after_delete: bool) {
        let group = crate::review::ReviewGroup {
            id: format!("solo-{id}"),
            kind: crate::review::GroupKind::Normal,
            member_ids: vec![id.to_string()],
        };
        book.apply(crate::review::Decision::Delete, &group).unwrap();
        if like_after_delete {
            book.toggle_like(id);
        }
    }

    #[test]
    fn checked_batch_clears_only_selected_candidates() {
        let manifest = manifest();
        let mut book = ReviewBook::default();
        mark_deleted(&mut book, "4142", false);
        mark_deleted(&mut book, "4145", false);
        mark_deleted(&mut book, "4146", true);
        let saved_conflict = book.photo("4146");
        let revision = book.photo("4142").like_revision;
        let mut selected = BTreeSet::new();
        selected.insert("4142".to_string());
        selected.insert("4146".to_string());

        let cleared = clear_checked_delete_marks(&mut book, &manifest, &selected, &context()).unwrap();
        assert_eq!(cleared, 1);
        assert_eq!(book.photo("4142").disposition, Disposition::Pending);
        assert!(!book.photo("4142").liked);
        assert_eq!(book.photo("4142").like_revision, revision);
        assert_eq!(book.photo("4145").disposition, Disposition::Deleted);
        assert!(saved_conflict.liked);
        assert_eq!(book.photo("4146"), saved_conflict);

        let stale = TrashMarkContext {
            dialog_manifest_id: SessionId(1),
            ..context()
        };
        let before = book.clone();
        assert!(clear_checked_delete_marks(&mut book, &manifest, &selected, &stale).is_none());
        assert_eq!(book, before);
    }
}
