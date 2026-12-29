// version: 1.0
// author: wilbur
// decription: 分组请求、分组快照与发布用的组

//! 对齐 `groupingModels.swift`。选片事务仍用 `ReviewGroup`，这里多最低分和摘要。

use crate::ids::SessionId;
use crate::models::photo::{PhotoAsset, RootIdentity};
use crate::review::{GroupKind, ReviewGroup};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupingSource {
    DateOnly,
    Sample,
    Similarity,
}

impl GroupingSource {
    pub fn name(self) -> &'static str {
        match self {
            Self::DateOnly => "dateOnly",
            Self::Sample => "sample",
            Self::Similarity => "similarity",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SourceKind {
    Jpeg,
    RawPreview,
    RawDecode,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GroupingRequest {
    pub request_id: SessionId,
    pub library_id: String,
    pub manifest_revision: SessionId,
    pub root: Option<RootIdentity>,
    pub photos: Vec<PhotoAsset>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PhotoQuality {
    pub exposure_good: f64,
    pub median_luma: f64,
    pub active_cells: i32,
    pub sharpness: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PhotoAnalysisSummary {
    pub photo_id: String,
    pub analyzed: bool,
    pub used_source: Option<SourceKind>,
    pub source_width: i32,
    pub source_height: i32,
    pub keypoints: i32,
    pub weak_keypoints: i32,
    pub quality: PhotoQuality,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PhotoFailure {
    pub photo_id: String,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairDiagnostic {
    pub first: String,
    pub second: String,
    pub reason: String,
    pub details: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairSummary {
    pub total_pairs: u64,
    pub source_unavailable_count: u64,
    pub compute_failed_count: u64,
    pub diagnostics: Vec<PairDiagnostic>,
    pub compared_pairs: Option<u64>,
    pub skipped_pairs: Option<u64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SnapshotGroup {
    pub group_id: String,
    pub kind: GroupKind,
    pub member_ids: Vec<String>,
    pub min_pair_score: Option<f64>,
    pub min_pair_first: Option<String>,
    pub min_pair_second: Option<String>,
}

impl SnapshotGroup {
    pub fn to_review_group(&self) -> ReviewGroup {
        ReviewGroup {
            id: self.group_id.clone(),
            kind: self.kind,
            member_ids: self.member_ids.clone(),
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct DayGrouping {
    pub day_key: String,
    pub ordered_ids: Vec<String>,
    pub normal_group: Option<SnapshotGroup>,
    pub similar_groups: Vec<SnapshotGroup>,
    pub time_fallback_count: i32,
    pub failures: Vec<PhotoFailure>,
    pub photo_summaries: Option<Vec<PhotoAnalysisSummary>>,
    pub pair_summary: Option<PairSummary>,
}

impl DayGrouping {
    pub fn groups(&self) -> Vec<&SnapshotGroup> {
        let mut groups = Vec::new();
        if let Some(group) = &self.normal_group {
            groups.push(group);
        }
        groups.extend(self.similar_groups.iter());
        groups
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SelectionSnapshotProvenance {
    pub analysis_request_id: SessionId,
    pub analysis_manifest_revision: SessionId,
    pub filtered: bool,
    pub requires_review: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct GroupingSnapshot {
    pub request_id: SessionId,
    pub library_id: String,
    pub manifest_revision: SessionId,
    pub source: GroupingSource,
    pub days: Vec<DayGrouping>,
    pub algorithm_version: Option<String>,
    pub feature_fingerprint: Option<String>,
    pub evidence_fingerprint: Option<String>,
    pub config_fingerprint: Option<String>,
    pub selection_provenance: Option<SelectionSnapshotProvenance>,
}
