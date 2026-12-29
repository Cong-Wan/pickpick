// version: 1.0
// author: wilbur
// decription: 移入废纸篓后的列表映射与放回属性恢复

//! 对齐 `trashSelectionBuilder` 和 `trashRestoreBuilder`。
//!
//! 这里不调用回收站。放回成功后的照片沿用删除前的显示名、拍摄时间和原图像素尺寸。
//! 移入后的列表只丢掉已经移走的成员，不重新分析。

use std::collections::{BTreeMap, BTreeSet};

use crate::ids::{selection_group_id, SessionId};
use crate::models::{
    AcceptedLibrary, DayGrouping, GroupingSnapshot, GroupingSource, LibraryManifest, PhotoAsset,
    PhotoFailure, RootIdentity, SelectionSnapshotProvenance, SnapshotGroup, SourceFile,
};
use crate::partition::partition_batches;
use crate::review::{Disposition, GroupKind, GroupReviewState, ReviewBook};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashSourceChange {
    pub photo_id: String,
    pub relative_name: String,
    pub content_version: u64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashPublishInput {
    pub operation_id: SessionId,
    pub library_id: String,
    pub old_revision: SessionId,
    pub old_root: Option<RootIdentity>,
    pub old_manifest: LibraryManifest,
    pub old_photos: Vec<PhotoAsset>,
    pub old_snapshot: Option<GroupingSnapshot>,
    pub old_reviews: ReviewBook,
    pub scanned: LibraryManifest,
    pub moved_relative_names: BTreeSet<String>,
    pub new_revision: SessionId,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashPublished {
    pub manifest: LibraryManifest,
    pub snapshot: GroupingSnapshot,
    pub reviews: ReviewBook,
    pub residual_photo_ids: BTreeSet<String>,
    pub requires_review: bool,
    pub reused_grouping: bool,
    pub note: String,
    pub changes: Vec<TrashSourceChange>,
    pub remaining_photos: usize,
    pub empty_library: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum TrashPublishPlan {
    Ready(TrashPublished),
    RootChanged { message: String },
    Invalid { message: String, changes: Vec<TrashSourceChange> },
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashRestoreInput {
    pub operation_id: SessionId,
    pub library_id: String,
    pub old_revision: SessionId,
    pub old_root: Option<RootIdentity>,
    pub scanned: LibraryManifest,
    pub pre_delete_library: Option<AcceptedLibrary>,
    pub pre_delete_snapshot: Option<GroupingSnapshot>,
    pub pre_delete_reviews: ReviewBook,
    pub pre_delete_photos: Vec<PhotoAsset>,
    pub pre_delete_residual_photo_ids: BTreeSet<String>,
    pub pre_delete_note: Option<String>,
    pub restored_relative_names: BTreeSet<String>,
    pub new_revision: SessionId,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TrashRestorePublished {
    pub manifest: LibraryManifest,
    pub snapshot: GroupingSnapshot,
    pub reviews: ReviewBook,
    pub residual_photo_ids: BTreeSet<String>,
    pub requires_review: bool,
    pub note: String,
    pub remaining_photos: usize,
    pub empty_library: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum TrashRestorePlan {
    Ready(TrashRestorePublished),
    Invalid { message: String },
}

pub fn build_trash_publish(input: &TrashPublishInput) -> TrashPublishPlan {
    let scanned = &input.scanned;
    if scanned.library_id != input.library_id || scanned.root != input.old_root {
        return TrashPublishPlan::RootChanged {
            message: "重新扫描发现根目录身份或图库标识已变化，已停止更新当前图库".to_string(),
        };
    }

    let old_photos = ordered_old_photos(&input.old_manifest, &input.old_photos);
    let mut old_by_id: BTreeMap<&str, &PhotoAsset> = BTreeMap::new();
    let mut old_files: BTreeMap<&str, (&str, &SourceFile)> = BTreeMap::new();
    for photo in &old_photos {
        old_by_id.insert(photo.id.as_str(), photo);
        for file in &photo.files {
            old_files.insert(file.relative_name.as_str(), (photo.id.as_str(), file));
        }
    }
    let mut new_files: BTreeMap<&str, (&str, &SourceFile)> = BTreeMap::new();
    for photo in &scanned.photos {
        for file in &photo.files {
            new_files.insert(file.relative_name.as_str(), (photo.id.as_str(), file));
        }
    }

    let moved = &input.moved_relative_names;
    let mut consistent = true;
    let mut differences = Vec::new();
    for name in moved {
        if !old_files.contains_key(name.as_str()) {
            consistent = false;
        }
    }
    let expected: BTreeSet<&str> = old_files.keys().copied().filter(|name| !moved.contains(*name)).collect();
    for (name, &(_photo_id, file)) in &new_files {
        if !expected.contains(name) {
            consistent = false;
            if let Some((old_photo, old_file)) = old_files.get(name) {
                if old_file.version != file.version || old_file.kind != file.kind {
                    differences.push(source_change(old_photo, old_file));
                }
            }
            continue;
        }
        let Some((old_photo, old_file)) = old_files.get(name) else {
            continue;
        };
        if old_file.version != file.version || old_file.kind != file.kind {
            consistent = false;
            differences.push(source_change(old_photo, old_file));
        }
    }
    for name in &expected {
        if new_files.contains_key(name) {
            continue;
        }
        if let Some((old_photo, old_file)) = old_files.get(name) {
            consistent = false;
            differences.push(source_change(old_photo, old_file));
        }
    }
    differences = unique_changes(differences);

    let mut old_to_new: BTreeMap<String, String> = BTreeMap::new();
    let mut new_to_old: BTreeMap<String, String> = BTreeMap::new();
    let mut residual_ids = BTreeSet::new();
    for new_photo in &scanned.photos {
        let Some(old_photo) = old_by_id.get(new_photo.id.as_str()) else {
            continue;
        };
        if !same_file_set(old_photo, new_photo) {
            continue;
        }
        old_to_new.insert(old_photo.id.clone(), new_photo.id.clone());
        new_to_old.insert(new_photo.id.clone(), old_photo.id.clone());
    }
    for old_photo in &old_photos {
        if old_to_new.contains_key(&old_photo.id) {
            continue;
        }
        let surviving: Vec<&SourceFile> = old_photo
            .files
            .iter()
            .filter(|file| !moved.contains(&file.relative_name))
            .collect();
        if surviving.is_empty() || surviving.len() >= old_photo.files.len() {
            continue;
        }
        let names: BTreeSet<&str> = surviving.iter().map(|file| file.relative_name.as_str()).collect();
        let matches: Vec<&PhotoAsset> = scanned
            .photos
            .iter()
            .filter(|new_photo| {
                if new_to_old.contains_key(&new_photo.id) {
                    return false;
                }
                let new_names: BTreeSet<&str> = new_photo.files.iter().map(|file| file.relative_name.as_str()).collect();
                if new_names != names || new_photo.files.len() != surviving.len() {
                    return false;
                }
                new_photo.files.iter().all(|new_file| {
                    surviving.iter().any(|old_file| {
                        old_file.relative_name == new_file.relative_name && old_file.version == new_file.version
                    })
                })
            })
            .collect();
        if matches.len() == 1 {
            let new_photo = matches[0];
            old_to_new.insert(old_photo.id.clone(), new_photo.id.clone());
            new_to_old.insert(new_photo.id.clone(), old_photo.id.clone());
            residual_ids.insert(new_photo.id.clone());
        }
    }

    let all_new_mapped = scanned.photos.iter().all(|photo| new_to_old.contains_key(&photo.id));
    let all_old_accounted = old_photos.iter().all(|photo| {
        old_to_new.contains_key(&photo.id) || photo.files.iter().all(|file| moved.contains(&file.relative_name))
    });

    let mut new_photos = Vec::new();
    for new_photo in &scanned.photos {
        let photo = if let Some(old_id) = new_to_old.get(&new_photo.id) {
            if residual_ids.contains(&new_photo.id) {
                new_photo.clone()
            } else if let Some(old_photo) = old_by_id.get(old_id.as_str()) {
                enrich_kept_photo(new_photo, old_photo)
            } else {
                new_photo.clone()
            }
        } else {
            new_photo.clone()
        };
        new_photos.push(photo);
    }
    let new_manifest = manifest_with_photos(scanned, new_photos);

    let mut states = Vec::new();
    for new_photo in &scanned.photos {
        let Some(old_id) = new_to_old.get(&new_photo.id) else {
            continue;
        };
        let Some(mut state) = input.old_reviews.stored_photo(old_id) else {
            continue;
        };
        if residual_ids.contains(&new_photo.id) {
            state.disposition = Disposition::Pending;
        }
        states.push((new_photo.id.clone(), state));
    }

    if consistent && all_new_mapped && all_old_accounted {
        if let Some(old_snapshot) = &input.old_snapshot {
            if let Some(reused) = reused_days(old_snapshot, &old_to_new, &input.old_reviews, &new_manifest, &input.library_id)
            {
                if covers_all(&reused.days, &new_manifest.photos) {
                    let mut reviews = ReviewBook::default();
                    reviews.install_selection(states, reused.groups);
                    let base_request = old_snapshot
                        .selection_provenance
                        .as_ref()
                        .map(|item| item.analysis_request_id)
                        .unwrap_or(old_snapshot.request_id);
                    let base_revision = old_snapshot
                        .selection_provenance
                        .as_ref()
                        .map(|item| item.analysis_manifest_revision)
                        .unwrap_or(old_snapshot.manifest_revision);
                    let snapshot = GroupingSnapshot {
                        request_id: old_snapshot.request_id,
                        library_id: input.library_id.clone(),
                        manifest_revision: input.new_revision,
                        source: old_snapshot.source,
                        days: reused.days,
                        algorithm_version: old_snapshot.algorithm_version.clone(),
                        feature_fingerprint: old_snapshot.feature_fingerprint.clone(),
                        evidence_fingerprint: old_snapshot.evidence_fingerprint.clone(),
                        config_fingerprint: old_snapshot.config_fingerprint.clone(),
                        selection_provenance: Some(SelectionSnapshotProvenance {
                            analysis_request_id: base_request,
                            analysis_manifest_revision: base_revision,
                            filtered: true,
                            requires_review: false,
                        }),
                    };
                    let note = if residual_ids.is_empty() {
                        "沿用上次分组，已排除移入废纸篓的照片".to_string()
                    } else {
                        format!(
                            "沿用上次分组，已排除移入废纸篓的照片；有 {} 张照片配对仅剩一个文件，待核对",
                            residual_ids.len()
                        )
                    };
                    return TrashPublishPlan::Ready(TrashPublished {
                        remaining_photos: new_manifest.photos.len(),
                        empty_library: new_manifest.photos.is_empty(),
                        manifest: new_manifest,
                        snapshot,
                        reviews,
                        requires_review: !residual_ids.is_empty(),
                        reused_grouping: true,
                        note,
                        changes: Vec::new(),
                        residual_photo_ids: residual_ids,
                    });
                }
            }
        }
    }

    let Ok(batches) = partition_batches(&new_manifest.photos) else {
        return TrashPublishPlan::Invalid {
            message: "无法构造当前选片列表：照片标识或拍摄时间无效".to_string(),
            changes: differences,
        };
    };
    let mut days = Vec::new();
    for batch in batches {
        if batch.photos.is_empty() {
            continue;
        }
        let ordered_ids: Vec<String> = batch.photos.iter().map(|photo| photo.id.clone()).collect();
        let normal = SnapshotGroup {
            group_id: selection_group_id(GroupKind::Normal, &input.library_id, &batch.day_key, &ordered_ids),
            kind: GroupKind::Normal,
            member_ids: ordered_ids.clone(),
            min_pair_score: None,
            min_pair_first: None,
            min_pair_second: None,
        };
        days.push(DayGrouping {
            day_key: batch.day_key,
            ordered_ids,
            normal_group: Some(normal),
            similar_groups: Vec::new(),
            time_fallback_count: batch.time_fallback_count,
            failures: Vec::new(),
            photo_summaries: None,
            pair_summary: None,
        });
    }
    let original = input.old_snapshot.as_ref();
    let base_request = original
        .and_then(|snapshot| snapshot.selection_provenance.as_ref().map(|item| item.analysis_request_id))
        .or_else(|| original.map(|snapshot| snapshot.request_id))
        .unwrap_or(input.operation_id);
    let base_revision = original
        .and_then(|snapshot| {
            snapshot
                .selection_provenance
                .as_ref()
                .map(|item| item.analysis_manifest_revision)
        })
        .or_else(|| original.map(|snapshot| snapshot.manifest_revision))
        .unwrap_or(input.old_revision);
    let snapshot = GroupingSnapshot {
        request_id: original.map(|item| item.request_id).unwrap_or(input.operation_id),
        library_id: input.library_id.clone(),
        manifest_revision: input.new_revision,
        source: original.map(|item| item.source).unwrap_or(GroupingSource::DateOnly),
        days,
        algorithm_version: original.and_then(|item| item.algorithm_version.clone()),
        feature_fingerprint: original.and_then(|item| item.feature_fingerprint.clone()),
        evidence_fingerprint: original.and_then(|item| item.evidence_fingerprint.clone()),
        config_fingerprint: original.and_then(|item| item.config_fingerprint.clone()),
        selection_provenance: Some(SelectionSnapshotProvenance {
            analysis_request_id: base_request,
            analysis_manifest_revision: base_revision,
            filtered: true,
            requires_review: true,
        }),
    };
    let mut reviews = ReviewBook::default();
    reviews.install_selection(states, Vec::new());
    let remaining = new_manifest.photos.len();
    TrashPublishPlan::Ready(TrashPublished {
        manifest: new_manifest,
        snapshot,
        reviews,
        residual_photo_ids: residual_ids,
        requires_review: true,
        reused_grouping: false,
        note: "检测到无法解释的文件变化，已停止套用原分组，请逐项核对剩余照片".to_string(),
        changes: differences,
        remaining_photos: remaining,
        empty_library: remaining == 0,
    })
}

pub fn build_trash_restore(input: &TrashRestoreInput) -> TrashRestorePlan {
    let scanned = &input.scanned;
    if scanned.library_id != input.library_id || scanned.root != input.old_root {
        return TrashRestorePlan::Invalid {
            message: "重新扫描发现根目录身份或图库标识已变化，未更新当前图库".to_string(),
        };
    }
    let scanned_names: BTreeSet<&str> = scanned
        .photos
        .iter()
        .flat_map(|photo| photo.files.iter().map(|file| file.relative_name.as_str()))
        .collect();
    if let Some(missing) = input
        .restored_relative_names
        .iter()
        .find(|name| !scanned_names.contains(name.as_str()))
    {
        return TrashRestorePlan::Invalid {
            message: format!("重新扫描未找到已放回的 {missing}，未更新当前图库"),
        };
    }
    if let Some(reused) = reuse_pre_delete(input) {
        return TrashRestorePlan::Ready(reused);
    }
    fallback_restore(input)
}

fn reuse_pre_delete(input: &TrashRestoreInput) -> Option<TrashRestorePublished> {
    let old_library = input.pre_delete_library.as_ref()?;
    let old_snapshot = input.pre_delete_snapshot.as_ref()?;
    if old_library.manifest.library_id != input.library_id || old_library.manifest.root != input.old_root {
        return None;
    }
    let old_manifest = &old_library.manifest;
    let old_ids: BTreeSet<&str> = old_manifest.photos.iter().map(|photo| photo.id.as_str()).collect();
    let snapshot_ids: BTreeSet<&str> = old_snapshot
        .days
        .iter()
        .flat_map(|day| day.ordered_ids.iter().map(String::as_str))
        .collect();
    let scanned_ids: BTreeSet<&str> = input.scanned.photos.iter().map(|photo| photo.id.as_str()).collect();
    if old_ids != snapshot_ids || old_ids != scanned_ids || old_manifest.photos.len() != input.scanned.photos.len() {
        return None;
    }
    let old_by_id: BTreeMap<&str, &PhotoAsset> = old_manifest.photos.iter().map(|photo| (photo.id.as_str(), photo)).collect();
    let enriched_by_id: BTreeMap<&str, &PhotoAsset> =
        input.pre_delete_photos.iter().map(|photo| (photo.id.as_str(), photo)).collect();
    let mut new_photos = Vec::new();
    for scanned_photo in &input.scanned.photos {
        let manifest_photo = old_by_id.get(scanned_photo.id.as_str())?;
        if !same_names(manifest_photo, scanned_photo) {
            return None;
        }
        let old_photo = enriched_by_id
            .get(scanned_photo.id.as_str())
            .copied()
            .filter(|photo| same_names(photo, scanned_photo))
            .unwrap_or(*manifest_photo);
        let mut files = Vec::new();
        for file in &scanned_photo.files {
            let mut enriched = file.clone();
            if let Some(old_file) = old_photo.files.iter().find(|item| item.relative_name == file.relative_name) {
                enriched.pixel_width = old_file.pixel_width;
                enriched.pixel_height = old_file.pixel_height;
                enriched.exif_orientation = old_file.exif_orientation;
            }
            files.push(enriched);
        }
        new_photos.push(PhotoAsset {
            id: scanned_photo.id.clone(),
            library_id: input.library_id.clone(),
            display_name: old_photo.display_name.clone(),
            files,
            captured: old_photo.captured,
            sample: scanned_photo.sample.clone(),
        });
    }
    let manifest = manifest_with_photos(&input.scanned, new_photos);
    let snapshot = GroupingSnapshot {
        request_id: old_snapshot.request_id,
        library_id: input.library_id.clone(),
        manifest_revision: input.new_revision,
        source: old_snapshot.source,
        days: old_snapshot.days.clone(),
        algorithm_version: old_snapshot.algorithm_version.clone(),
        feature_fingerprint: old_snapshot.feature_fingerprint.clone(),
        evidence_fingerprint: old_snapshot.evidence_fingerprint.clone(),
        config_fingerprint: old_snapshot.config_fingerprint.clone(),
        selection_provenance: old_snapshot.selection_provenance.clone(),
    };
    let mut states = Vec::new();
    for photo in &manifest.photos {
        let mut state = input.pre_delete_reviews.stored_photo(&photo.id).unwrap_or_default();
        if photo
            .files
            .iter()
            .any(|file| input.restored_relative_names.contains(&file.relative_name))
        {
            state.disposition = Disposition::Pending;
        }
        states.push((photo.id.clone(), state));
    }
    let group_ids: BTreeSet<&str> = old_snapshot
        .days
        .iter()
        .flat_map(|day| day.groups().into_iter().map(|group| group.group_id.as_str()))
        .collect();
    let mut groups = Vec::new();
    for group_id in group_ids {
        if let Some(state) = input.pre_delete_reviews.stored_group(group_id) {
            groups.push((group_id.to_string(), state));
        }
    }
    let photo_ids: BTreeSet<String> = manifest.photos.iter().map(|photo| photo.id.clone()).collect();
    let residual: BTreeSet<String> = input
        .pre_delete_residual_photo_ids
        .intersection(&photo_ids)
        .cloned()
        .collect();
    let mut reviews = ReviewBook::default();
    reviews.install_selection(states, groups);
    let note = input.pre_delete_note.clone().unwrap_or_default();
    Some(TrashRestorePublished {
        remaining_photos: manifest.photos.len(),
        empty_library: manifest.photos.is_empty(),
        requires_review: !residual.is_empty(),
        manifest,
        snapshot,
        reviews,
        residual_photo_ids: residual,
        note,
    })
}

fn fallback_restore(input: &TrashRestoreInput) -> TrashRestorePlan {
    let new_photos = input.scanned.photos.clone();
    let Ok(batches) = partition_batches(&new_photos) else {
        return TrashRestorePlan::Invalid {
            message: "无法构造当前选片列表：照片标识或拍摄时间无效".to_string(),
        };
    };
    let mut days = Vec::new();
    for batch in batches {
        if batch.photos.is_empty() {
            continue;
        }
        let ordered_ids: Vec<String> = batch.photos.iter().map(|photo| photo.id.clone()).collect();
        let normal = SnapshotGroup {
            group_id: selection_group_id(GroupKind::Normal, &input.library_id, &batch.day_key, &ordered_ids),
            kind: GroupKind::Normal,
            member_ids: ordered_ids.clone(),
            min_pair_score: None,
            min_pair_first: None,
            min_pair_second: None,
        };
        days.push(DayGrouping {
            day_key: batch.day_key,
            ordered_ids,
            normal_group: Some(normal),
            similar_groups: Vec::new(),
            time_fallback_count: batch.time_fallback_count,
            failures: Vec::new(),
            photo_summaries: None,
            pair_summary: None,
        });
    }
    let original = input.pre_delete_snapshot.as_ref();
    let base_request = original
        .and_then(|snapshot| snapshot.selection_provenance.as_ref().map(|item| item.analysis_request_id))
        .or_else(|| original.map(|snapshot| snapshot.request_id))
        .unwrap_or(input.operation_id);
    let base_revision = original
        .and_then(|snapshot| {
            snapshot
                .selection_provenance
                .as_ref()
                .map(|item| item.analysis_manifest_revision)
        })
        .or_else(|| original.map(|snapshot| snapshot.manifest_revision))
        .unwrap_or(input.old_revision);
    let snapshot = GroupingSnapshot {
        request_id: original.map(|item| item.request_id).unwrap_or(input.operation_id),
        library_id: input.library_id.clone(),
        manifest_revision: input.new_revision,
        source: original.map(|item| item.source).unwrap_or(GroupingSource::DateOnly),
        days,
        algorithm_version: original.and_then(|item| item.algorithm_version.clone()),
        feature_fingerprint: original.and_then(|item| item.feature_fingerprint.clone()),
        evidence_fingerprint: original.and_then(|item| item.evidence_fingerprint.clone()),
        config_fingerprint: original.and_then(|item| item.config_fingerprint.clone()),
        selection_provenance: Some(SelectionSnapshotProvenance {
            analysis_request_id: base_request,
            analysis_manifest_revision: base_revision,
            filtered: true,
            requires_review: true,
        }),
    };
    let manifest = manifest_with_photos(&input.scanned, new_photos);
    TrashRestorePlan::Ready(TrashRestorePublished {
        remaining_photos: manifest.photos.len(),
        empty_library: manifest.photos.is_empty(),
        manifest,
        snapshot,
        reviews: ReviewBook::default(),
        residual_photo_ids: BTreeSet::new(),
        requires_review: true,
        note: "文件已放回原处；未能沿用上次分组，请逐项核对".to_string(),
    })
}

struct ReusedDays {
    days: Vec<DayGrouping>,
    groups: Vec<(String, GroupReviewState)>,
}

fn reused_days(
    old_snapshot: &GroupingSnapshot,
    old_to_new: &BTreeMap<String, String>,
    old_reviews: &ReviewBook,
    manifest: &LibraryManifest,
    library_id: &str,
) -> Option<ReusedDays> {
    let mut days = Vec::new();
    let mut groups = Vec::new();
    let photos_by_id: BTreeMap<&str, &PhotoAsset> = manifest.photos.iter().map(|photo| (photo.id.as_str(), photo)).collect();
    for old_day in &old_snapshot.days {
        let mapped_order = dedupe(old_day.ordered_ids.iter().filter_map(|id| old_to_new.get(id)).cloned());
        let old_normal_mapped = dedupe(
            old_day
                .normal_group
                .as_ref()
                .map(|group| {
                    group
                        .member_ids
                        .iter()
                        .filter_map(|id| old_to_new.get(id))
                        .cloned()
                        .collect::<Vec<String>>()
                })
                .unwrap_or_default(),
        );
        let mut similar_results = Vec::new();
        let mut demoted = Vec::new();
        for old_similar in &old_day.similar_groups {
            let mapped = dedupe(old_similar.member_ids.iter().filter_map(|id| old_to_new.get(id)).cloned());
            if mapped.is_empty() {
                continue;
            }
            if mapped.len() == 1 {
                demoted.push(mapped[0].clone());
                continue;
            }
            if mapped == old_similar.member_ids {
                if let Some(state) = old_reviews.stored_group(&old_similar.group_id) {
                    groups.push((old_similar.group_id.clone(), state));
                }
                similar_results.push(old_similar.clone());
            } else {
                similar_results.push(SnapshotGroup {
                    group_id: selection_group_id(GroupKind::Similar, library_id, &old_day.day_key, &mapped),
                    kind: GroupKind::Similar,
                    member_ids: mapped,
                    min_pair_score: old_similar.min_pair_score,
                    min_pair_first: old_similar.min_pair_first.clone(),
                    min_pair_second: old_similar.min_pair_second.clone(),
                });
            }
        }
        let mut normal_set = BTreeSet::new();
        for id in old_normal_mapped.iter().chain(demoted.iter()) {
            normal_set.insert(id.clone());
        }
        let normal_ids: Vec<String> = mapped_order.iter().filter(|id| normal_set.contains(*id)).cloned().collect();
        let normal = if let Some(old_normal) = &old_day.normal_group {
            if normal_ids == old_normal.member_ids {
                if let Some(state) = old_reviews.stored_group(&old_normal.group_id) {
                    groups.push((old_normal.group_id.clone(), state));
                }
                Some(old_normal.clone())
            } else if !normal_ids.is_empty() {
                Some(SnapshotGroup {
                    group_id: selection_group_id(GroupKind::Normal, library_id, &old_day.day_key, &normal_ids),
                    kind: GroupKind::Normal,
                    member_ids: normal_ids,
                    min_pair_score: None,
                    min_pair_first: None,
                    min_pair_second: None,
                })
            } else {
                None
            }
        } else if !normal_ids.is_empty() {
            Some(SnapshotGroup {
                group_id: selection_group_id(GroupKind::Normal, library_id, &old_day.day_key, &normal_ids),
                kind: GroupKind::Normal,
                member_ids: normal_ids,
                min_pair_score: None,
                min_pair_first: None,
                min_pair_second: None,
            })
        } else {
            None
        };
        if mapped_order.is_empty() {
            continue;
        }
        let mut covered = BTreeSet::new();
        let mut duplicated = false;
        for id in normal.as_ref().map(|group| group.member_ids.as_slice()).unwrap_or(&[]) {
            if !covered.insert(id.clone()) {
                duplicated = true;
            }
        }
        for group in &similar_results {
            for id in &group.member_ids {
                if !covered.insert(id.clone()) {
                    duplicated = true;
                }
            }
        }
        if duplicated || covered != mapped_order.iter().cloned().collect::<BTreeSet<_>>() {
            return None;
        }
        let failures = old_day
            .failures
            .iter()
            .filter_map(|failure| {
                let id = old_to_new.get(&failure.photo_id)?.clone();
                Some(PhotoFailure {
                    photo_id: id,
                    reason: failure.reason.clone(),
                })
            })
            .collect();
        let fallback = mapped_order
            .iter()
            .filter(|id| {
                photos_by_id
                    .get(id.as_str())
                    .is_some_and(|photo| photo.captured.source == crate::models::TimeSource::FileModified)
            })
            .count() as i32;
        let summaries = old_day.photo_summaries.as_ref().map(|items| {
            items
                .iter()
                .filter_map(|summary| {
                    let mapped_id = old_to_new.get(&summary.photo_id)?.clone();
                    let mut copied = summary.clone();
                    copied.photo_id = mapped_id;
                    Some(copied)
                })
                .collect()
        });
        days.push(DayGrouping {
            day_key: old_day.day_key.clone(),
            ordered_ids: mapped_order,
            normal_group: normal,
            similar_groups: similar_results,
            time_fallback_count: fallback,
            failures,
            photo_summaries: summaries,
            pair_summary: old_day.pair_summary.clone(),
        });
    }
    Some(ReusedDays { days, groups })
}

fn covers_all(days: &[DayGrouping], photos: &[PhotoAsset]) -> bool {
    let mut seen = BTreeSet::new();
    for day in days {
        for id in &day.ordered_ids {
            if !photos.iter().any(|photo| photo.id == *id) || !seen.insert(id.clone()) {
                return false;
            }
        }
    }
    seen.len() == photos.len()
}

fn ordered_old_photos(manifest: &LibraryManifest, extras: &[PhotoAsset]) -> Vec<PhotoAsset> {
    let extras_by_id: BTreeMap<&str, &PhotoAsset> = extras.iter().map(|photo| (photo.id.as_str(), photo)).collect();
    let mut result = Vec::new();
    let mut seen = BTreeSet::new();
    for photo in &manifest.photos {
        result.push(extras_by_id.get(photo.id.as_str()).map(|item| (*item).clone()).unwrap_or_else(|| photo.clone()));
        seen.insert(photo.id.clone());
    }
    for photo in extras {
        if seen.insert(photo.id.clone()) {
            result.push(photo.clone());
        }
    }
    result
}

fn same_file_set(old: &PhotoAsset, new: &PhotoAsset) -> bool {
    if old.files.len() != new.files.len() {
        return false;
    }
    for file in &new.files {
        let Some(previous) = old.files.iter().find(|item| item.relative_name == file.relative_name) else {
            return false;
        };
        if previous.version != file.version || previous.kind != file.kind {
            return false;
        }
    }
    true
}

fn same_names(old: &PhotoAsset, new: &PhotoAsset) -> bool {
    if old.files.len() != new.files.len() {
        return false;
    }
    let old_names: BTreeSet<&str> = old.files.iter().map(|file| file.relative_name.as_str()).collect();
    let new_names: BTreeSet<&str> = new.files.iter().map(|file| file.relative_name.as_str()).collect();
    old_names == new_names
}

fn enrich_kept_photo(new_photo: &PhotoAsset, old_photo: &PhotoAsset) -> PhotoAsset {
    let files = new_photo
        .files
        .iter()
        .map(|new_file| {
            let mut enriched = new_file.clone();
            if let Some(old_file) = old_photo.files.iter().find(|item| {
                item.relative_name == new_file.relative_name && item.version == new_file.version && item.kind == new_file.kind
            }) {
                enriched.pixel_width = old_file.pixel_width;
                enriched.pixel_height = old_file.pixel_height;
                enriched.exif_orientation = old_file.exif_orientation;
            }
            enriched
        })
        .collect();
    PhotoAsset {
        id: new_photo.id.clone(),
        library_id: new_photo.library_id.clone(),
        display_name: new_photo.display_name.clone(),
        files,
        captured: old_photo.captured,
        sample: new_photo.sample.clone(),
    }
}

fn manifest_with_photos(scanned: &LibraryManifest, photos: Vec<PhotoAsset>) -> LibraryManifest {
    LibraryManifest {
        library_id: scanned.library_id.clone(),
        name: scanned.name.clone(),
        root: scanned.root.clone(),
        sample_id: scanned.sample_id.clone(),
        time_zone_id: scanned.time_zone_id.clone(),
        photos,
        warnings: scanned.warnings.clone(),
    }
}

fn source_change(photo_id: &str, file: &SourceFile) -> TrashSourceChange {
    TrashSourceChange {
        photo_id: photo_id.to_string(),
        relative_name: file.relative_name.clone(),
        content_version: file.content_version,
    }
}

fn unique_changes(changes: Vec<TrashSourceChange>) -> Vec<TrashSourceChange> {
    let mut seen = BTreeSet::new();
    let mut result = Vec::new();
    for change in changes {
        let key = (change.photo_id.clone(), change.relative_name.clone(), change.content_version);
        if seen.insert(key) {
            result.push(change);
        }
    }
    result
}

fn dedupe(ids: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut result = Vec::new();
    for id in ids {
        if seen.insert(id.clone()) {
            result.push(id);
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{CaptureTime, FileInstant, FileKind, FileVersion, TimeSource};
    use crate::review::{Decision, GroupKind, ReviewGroup};

    fn version() -> FileVersion {
        FileVersion {
            device: 7,
            inode: 8,
            file_type: 0,
            byte_size: 20,
            modified: Some(FileInstant { seconds: 3, nanoseconds: 0 }),
            changed: Some(FileInstant { seconds: 4, nanoseconds: 0 }),
        }
    }

    fn file(name: &str, kind: FileKind, width: i32, height: i32) -> SourceFile {
        SourceFile {
            path: format!("C:/album/{name}"),
            relative_name: name.to_string(),
            kind,
            version: version(),
            content_version: 11,
            pixel_width: width,
            pixel_height: height,
            exif_orientation: 1,
        }
    }

    fn captured() -> CaptureTime {
        CaptureTime {
            source: TimeSource::JpegCapture,
            year: 2024,
            month: 6,
            day: 18,
            hour: 10,
            minute: 0,
            second: 5,
            nanosecond: 0,
            utc_offset_minutes: Some(480),
        }
    }

    fn photo(id: &str, display: &str, files: Vec<SourceFile>, captured: CaptureTime) -> PhotoAsset {
        PhotoAsset {
            id: id.to_string(),
            library_id: "lib".to_string(),
            display_name: display.to_string(),
            files,
            captured,
            sample: None,
        }
    }

    fn root() -> RootIdentity {
        RootIdentity {
            path: "\\\\?\\Volume{album}\\".to_string(),
            device: 7,
            inode: 1,
        }
    }

    fn library(photos: Vec<PhotoAsset>) -> LibraryManifest {
        LibraryManifest {
            library_id: "lib".to_string(),
            name: "相册".to_string(),
            root: Some(root()),
            sample_id: None,
            time_zone_id: "+08:00".to_string(),
            photos,
            warnings: Vec::new(),
        }
    }

    fn day(ids: Vec<String>, normal: Option<SnapshotGroup>, similar: Vec<SnapshotGroup>) -> DayGrouping {
        DayGrouping {
            day_key: "2024-06-18".to_string(),
            ordered_ids: ids,
            normal_group: normal,
            similar_groups: similar,
            time_fallback_count: 0,
            failures: Vec::new(),
            photo_summaries: None,
            pair_summary: None,
        }
    }

    fn snapshot(days: Vec<DayGrouping>) -> GroupingSnapshot {
        GroupingSnapshot {
            request_id: SessionId(4),
            library_id: "lib".to_string(),
            manifest_revision: SessionId(2),
            source: GroupingSource::Similarity,
            days,
            algorithm_version: Some("2.0.0".to_string()),
            feature_fingerprint: Some("feature".to_string()),
            evidence_fingerprint: None,
            config_fingerprint: None,
            selection_provenance: None,
        }
    }

    fn mark(book: &mut ReviewBook, id: &str, decision: Decision) {
        let group = ReviewGroup {
            id: format!("mark-{id}"),
            kind: GroupKind::Normal,
            member_ids: vec![id.to_string()],
        };
        assert!(book.apply(decision, &group).is_some());
    }

    #[test]
    fn restore_reuses_display_name_capture_time_and_pixel_size() {
        let old = photo(
            "p",
            "湖边",
            vec![file("a.JPG", FileKind::Jpeg, 4000, 3000)],
            captured(),
        );
        let mut scanned_file = file("a.JPG", FileKind::Jpeg, 0, 0);
        scanned_file.exif_orientation = 0;
        let scanned_photo = photo("p", "a.JPG", vec![scanned_file], CaptureTime::missing());
        let manifest = library(vec![old.clone()]);
        let scanned = library(vec![scanned_photo]);
        let snap = snapshot(vec![day(
            vec!["p".to_string()],
            Some(SnapshotGroup {
                group_id: "normal-p".to_string(),
                kind: GroupKind::Normal,
                member_ids: vec!["p".to_string()],
                min_pair_score: None,
                min_pair_first: None,
                min_pair_second: None,
            }),
            Vec::new(),
        )]);
        let mut reviews = ReviewBook::default();
        mark(&mut reviews, "p", Decision::Delete);
        let mut restored = BTreeSet::new();
        restored.insert("a.JPG".to_string());
        let plan = build_trash_restore(&TrashRestoreInput {
            operation_id: SessionId(9),
            library_id: "lib".to_string(),
            old_revision: SessionId(2),
            old_root: Some(root()),
            scanned,
            pre_delete_library: Some(AcceptedLibrary {
                manifest: manifest.clone(),
                revision: SessionId(2),
            }),
            pre_delete_snapshot: Some(snap),
            pre_delete_reviews: reviews,
            pre_delete_photos: vec![old],
            pre_delete_residual_photo_ids: BTreeSet::new(),
            pre_delete_note: Some("沿用上次分组，已排除移入废纸篓的照片".to_string()),
            restored_relative_names: restored,
            new_revision: SessionId(10),
        });
        let TrashRestorePlan::Ready(published) = plan else {
            panic!("expected reuse, got {plan:?}");
        };
        let photo = &published.manifest.photos[0];
        assert_eq!(photo.display_name, "湖边");
        assert_eq!(photo.captured.day_key(), "2024-06-18");
        assert_eq!(photo.captured.clock(), "10:00:05");
        assert_eq!(photo.files[0].pixel_width, 4000);
        assert_eq!(photo.files[0].pixel_height, 3000);
        assert_eq!(photo.files[0].exif_orientation, 1);
        assert_eq!(published.reviews.stored_photo("p").unwrap().disposition, Disposition::Pending);
        assert_eq!(published.note, "沿用上次分组，已排除移入废纸篓的照片");
    }

    #[test]
    fn removing_one_pair_member_demotes_the_similar_group_and_marks_the_residual() {
        let pair = photo(
            "pair",
            "配对",
            vec![file("a.JPG", FileKind::Jpeg, 10, 20), file("a.RW2", FileKind::Raw, 10, 20)],
            captured(),
        );
        let keep = photo("keep", "留着", vec![file("b.JPG", FileKind::Jpeg, 30, 40)], captured());
        let similar = SnapshotGroup {
            group_id: "similar-old".to_string(),
            kind: GroupKind::Similar,
            member_ids: vec!["pair".to_string(), "keep".to_string()],
            min_pair_score: Some(0.2),
            min_pair_first: Some("pair".to_string()),
            min_pair_second: Some("keep".to_string()),
        };
        let manifest = library(vec![pair.clone(), keep.clone()]);
        let snap = snapshot(vec![day(vec!["pair".to_string(), "keep".to_string()], None, vec![similar])]);
        let mut reviews = ReviewBook::default();
        mark(&mut reviews, "pair", Decision::Delete);
        mark(&mut reviews, "keep", Decision::Keep);
        let mut only_jpg = pair.clone();
        only_jpg.id = "pair-jpg".to_string();
        only_jpg.files.retain(|file| file.relative_name == "a.JPG");
        only_jpg.display_name = "a.JPG".to_string();
        let scanned = library(vec![only_jpg, keep.clone()]);
        let mut moved = BTreeSet::new();
        moved.insert("a.RW2".to_string());
        let plan = build_trash_publish(&TrashPublishInput {
            operation_id: SessionId(8),
            library_id: "lib".to_string(),
            old_revision: SessionId(2),
            old_root: Some(root()),
            old_manifest: manifest,
            old_photos: vec![pair, keep],
            old_snapshot: Some(snap),
            old_reviews: reviews,
            scanned,
            moved_relative_names: moved,
            new_revision: SessionId(11),
        });
        let TrashPublishPlan::Ready(published) = plan else {
            panic!("expected mapping, got {plan:?}");
        };
        assert!(published.reused_grouping);
        assert!(published.note.contains("配对仅剩一个文件"));
        assert!(published.residual_photo_ids.contains("pair-jpg"));
        assert_eq!(published.reviews.stored_photo("pair-jpg").unwrap().disposition, Disposition::Pending);
        assert_eq!(published.reviews.stored_photo("keep").unwrap().disposition, Disposition::Kept);
        let day = &published.snapshot.days[0];
        assert_eq!(day.similar_groups.len(), 1);
        assert_eq!(day.similar_groups[0].member_ids, vec!["pair-jpg".to_string(), "keep".to_string()]);
        assert!(day.similar_groups[0].group_id != "similar-old");
        assert!(day.normal_group.is_none());
    }

    #[test]
    fn moving_a_whole_pair_drops_the_empty_similar_group() {
        let pair = photo(
            "pair",
            "配对",
            vec![file("a.JPG", FileKind::Jpeg, 10, 20), file("a.RW2", FileKind::Raw, 10, 20)],
            captured(),
        );
        let keep = photo("keep", "留着", vec![file("b.JPG", FileKind::Jpeg, 30, 40)], captured());
        let similar = SnapshotGroup {
            group_id: "similar-old".to_string(),
            kind: GroupKind::Similar,
            member_ids: vec!["pair".to_string(), "keep".to_string()],
            min_pair_score: Some(0.2),
            min_pair_first: Some("pair".to_string()),
            min_pair_second: Some("keep".to_string()),
        };
        let manifest = library(vec![pair.clone(), keep.clone()]);
        let snap = snapshot(vec![day(vec!["pair".to_string(), "keep".to_string()], None, vec![similar])]);
        let scanned = library(vec![keep]);
        let mut moved = BTreeSet::new();
        moved.insert("a.JPG".to_string());
        moved.insert("a.RW2".to_string());
        let plan = build_trash_publish(&TrashPublishInput {
            operation_id: SessionId(8),
            library_id: "lib".to_string(),
            old_revision: SessionId(2),
            old_root: Some(root()),
            old_manifest: manifest,
            old_photos: vec![pair],
            old_snapshot: Some(snap),
            old_reviews: ReviewBook::default(),
            scanned,
            moved_relative_names: moved,
            new_revision: SessionId(12),
        });
        let TrashPublishPlan::Ready(published) = plan else {
            panic!("expected mapping, got {plan:?}");
        };
        assert!(published.reused_grouping);
        assert_eq!(published.note, "沿用上次分组，已排除移入废纸篓的照片");
        assert!(published.residual_photo_ids.is_empty());
        assert_eq!(published.manifest.photos.len(), 1);
        assert_eq!(published.manifest.photos[0].id, "keep");
        let day = &published.snapshot.days[0];
        assert!(day.similar_groups.is_empty());
        let normal = day.normal_group.as_ref().expect("demoted singleton");
        assert_eq!(normal.member_ids, vec!["keep".to_string()]);
        assert_eq!(normal.kind, GroupKind::Normal);
    }
}
