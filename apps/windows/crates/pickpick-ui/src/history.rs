// version: 1.0
// author: wilbur
// decription: 复核分析历史、恢复当前图库的选片进度并在会话切换时保存
#![allow(non_snake_case)]

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use pickpick_core::{validate_snapshot, HistoryEntry, HistoryPhotoProgress, HistoryProgressRecord, HistorySnapshotRecord};
use pickpick_platform::{
    loadHistoryIndex, loadProgressHistory, loadSnapshotHistory, localTimeLabel, manifestFingerprint,
    rememberAnalysis, storeProgressHistory, storeSnapshotHistory,
};

use super::*;

#[derive(Default)]
pub(crate) struct HistoryState {
    pub entries: Vec<HistoryEntry>,
    pub offset: usize,
    pub restoredLabel: Option<String>,
    fingerprint: String,
    active: bool,
    progressUnreadable: bool,
    retryProgress: bool,
    pending: Option<Instant>,
    restoredGroups: Vec<ReviewGroup>,
}

impl Shell {
    pub(crate) fn loadHistoryEntries(&mut self) {
        self.history.entries = loadHistoryIndex();
    }

    pub(super) fn openHistory(&mut self) {
        if self.route != AppRoute::Home || self.dialog.is_some() || self.busy { return; }
        self.loadHistoryEntries();
        self.history.offset = 0;
        self.notice = None;
        self.dialog = Some(AppDialog::History);
    }

    pub(super) fn importHistoryEntry(&mut self, libraryId: &str) {
        if self.dialog != Some(AppDialog::History) { return; }
        let Some(entry) = self.history.entries.iter().find(|entry| entry.libraryId == libraryId) else { return };
        let folder = PathBuf::from(&entry.displayPath);
        self.dialog = None;
        self.import_path(&folder, true);
    }

    pub(super) fn markProgressDirty(&mut self) {
        if !self.history.fingerprint.is_empty() {
            self.history.pending.get_or_insert_with(Instant::now);
        }
    }

    pub(crate) fn progressSaveDelay(&self) -> Option<Duration> {
        if !self.history.active { return None; }
        self.history.pending.map(|at| Duration::from_secs(2).saturating_sub(at.elapsed()))
    }

    pub(crate) fn flushProgressHistory(&mut self) -> bool {
        if self.progressSaveDelay() != Some(Duration::ZERO) { return false; }
        self.writeProgressHistory();
        true
    }

    pub(super) fn writeProgressHistory(&mut self) {
        if !self.history.active || (self.history.pending.take().is_none() && !self.history.retryProgress) { return; }
        let (Some(manifest), Some(imported)) = (&self.manifest, &self.imported) else { return };
        if manifest.is_sample() || self.library_stale.is_some() { return; }
        let photos = manifest.photos.iter().filter_map(|photo| {
            let state = self.reviews.stored_photo(&photo.id)?;
            Some(HistoryPhotoProgress {
                photoId: photo.id.clone(),
                contentVersions: photo.files.iter().map(|file| file.content_version).collect(),
                state,
            })
        }).collect();
        let groups = if let Some(snapshot) = &self.snapshot {
            snapshot.days.iter().flat_map(|day| day.groups()).filter_map(|group| {
                self.reviews.stored_group(&group.group_id).map(|state| (group.to_review_group(), state))
            }).collect()
        } else {
            self.history.restoredGroups.iter().filter_map(|group| {
                self.reviews.stored_group(&group.id).map(|state| (group.clone(), state))
            }).collect()
        };
        let record = HistoryProgressRecord {
            libraryId: manifest.library_id.clone(),
            volumeSerial: imported.root.volume_serial,
            directoryId: imported.root.file_id,
            manifestFingerprint: self.history.fingerprint.clone(),
            selectedDay: self.selected_day.clone(),
            favoritesOnly: self.viewer.favorites_only,
            viewerPhotoId: self.viewer.photo_id.clone(),
            photos,
            groups,
        };
        match storeProgressHistory(&record) {
            Ok(()) => {
                self.history.retryProgress = false;
                self.history.progressUnreadable = false;
            }
            Err(message) => {
                self.history.retryProgress = true;
                self.notice = Some(crate::copy::historySaveFailed(&message));
            }
        }
    }

    pub(super) fn resetLibraryHistory(&mut self) {
        self.history.active = false;
        self.history.progressUnreadable = false;
        self.history.retryProgress = false;
        self.history.pending = None;
        self.history.fingerprint.clear();
        self.history.restoredGroups.clear();
        self.history.restoredLabel = None;
    }

    pub(super) fn refreshHistoryManifest(&mut self) {
        self.resetLibraryHistory();
        let (Some(manifest), Some(imported)) = (&self.manifest, &self.imported) else { return };
        self.history.fingerprint = manifestFingerprint(manifest, &imported.root, &imported.sources);
        self.history.active = !manifest.photos.is_empty();
        self.markProgressDirty();
    }

    pub(super) fn restoreProgressHistory(&mut self) {
        self.resetLibraryHistory();
        let (Some(manifest), Some(imported)) = (&self.manifest, &self.imported) else { return };
        self.history.fingerprint = manifestFingerprint(manifest, &imported.root, &imported.sources);
        let record = match loadProgressHistory(&manifest.library_id) {
            Ok(Some(record)) => record,
            Ok(None) => return,
            Err(_) => {
                self.history.progressUnreadable = true;
                self.notice = Some(crate::copy::PROGRESS_UNAVAILABLE.to_string());
                return;
            }
        };
        if record.volumeSerial != imported.root.volume_serial || record.directoryId != imported.root.file_id { return; }
        let stored: HashMap<_, _> = record.photos.iter().map(|item| (item.photoId.as_str(), item)).collect();
        let photos = manifest.photos.iter().filter_map(|photo| {
            let item = stored.get(photo.id.as_str())?;
            let matches = photo.files.iter().map(|file| file.content_version).eq(item.contentVersions.iter().copied());
            (matches && item.state.like_revision != u64::MAX).then(|| (photo.id.clone(), item.state))
        }).collect();
        let mut groups = Vec::new();
        // 文件替换后照片 ID 可能不变，旧的撤回步骤不能再修改同名的新照片。
        if record.manifestFingerprint == self.history.fingerprint {
            self.history.active = true;
            for (group, state) in record.groups {
                let members: HashSet<_> = group.member_ids.iter().map(String::as_str).collect();
                let valid = state.template_photo_id.as_deref().is_none_or(|id| members.contains(id))
                    && state.history.iter().all(|step| {
                        step.previous_template_id.as_deref().is_none_or(|id| members.contains(id))
                            && step.auto_kept.as_deref().is_none_or(|id| members.contains(id))
                            && step.changes.iter().all(|change| members.contains(change.photo_id.as_str()) && change.previous.like_revision != u64::MAX)
                    });
                if !valid { continue; }
                groups.push((group.id.clone(), state));
                self.history.restoredGroups.push(group);
            }
            self.viewer.favorites_only = record.favoritesOnly;
            self.viewer.photo_id = record.viewerPhotoId.filter(|id| manifest.photos.iter().any(|photo| photo.id == *id));
        }
        self.reviews.install_selection(photos, groups);
        self.selected_day = record.selectedDay;
    }

    pub(super) fn reconcileHistory(&mut self, next: &GroupingSnapshot) {
        let previous = match &self.snapshot {
            Some(snapshot) => snapshot.days.iter().flat_map(|day| day.groups()).map(|group| group.to_review_group()).collect(),
            None => std::mem::take(&mut self.history.restoredGroups),
        };
        if previous.is_empty() { return; }
        let current: Vec<_> = next.days.iter().flat_map(|day| day.groups()).map(|group| group.to_review_group()).collect();
        self.reviews.reconcile(&previous, &current);
    }

    pub(super) fn restoreFromHistory(&mut self) -> Result<bool, String> {
        if self.history.fingerprint.is_empty() { return Ok(false); }
        let record = self.manifest.as_ref().and_then(|album| loadSnapshotHistory(&album.library_id));
        let Some(record) = record else { return Ok(false) };
        let mut snapshot = record.snapshot;
        if record.manifestFingerprint != self.history.fingerprint
            || pickpick_ffi::analysisFingerprint().as_ref() != Some(&record.analysisFingerprint)
            || snapshot.source != GroupingSource::Similarity || snapshot.selection_provenance.is_some()
            || snapshot_all_failed(&snapshot) {
            return Ok(false);
        }
        let requestId = self.next_id();
        let Some(manifest) = &self.manifest else { return Ok(false) };
        snapshot.request_id = requestId;
        snapshot.manifest_revision = self.revision;
        let request = request_for(manifest, requestId, self.revision);
        if validate_snapshot(&snapshot, &request, &accepted(manifest, self.revision), GroupingSource::Similarity).is_err() {
            return Ok(false);
        }
        self.confirm_imported(manifest)?;
        self.publishAnalysis(snapshot);
        self.history.restoredLabel = Some(crate::copy::historyReused(&record.savedLabel));
        self.rememberHistory(record.savedLabel, false);
        Ok(true)
    }

    pub(super) fn saveSnapshotHistory(&mut self) {
        self.history.restoredLabel = None;
        if self.is_sample() || self.history.fingerprint.is_empty() { return; }
        let Some(analysisFingerprint) = pickpick_ffi::analysisFingerprint() else {
            self.notice = Some(crate::copy::historySaveFailed("无法读取分析配置"));
            return;
        };
        let Some(snapshot) = self.snapshot.take() else { return };
        let record = HistorySnapshotRecord {
            manifestFingerprint: self.history.fingerprint.clone(),
            analysisFingerprint,
            savedLabel: localTimeLabel(),
            snapshot,
        };
        let result = storeSnapshotHistory(&record);
        self.snapshot = Some(record.snapshot);
        match result {
            Ok(()) => self.rememberHistory(record.savedLabel, true),
            Err(message) => self.notice = Some(crate::copy::historySaveFailed(&message)),
        }
    }

    fn rememberHistory(&mut self, savedLabel: String, analyzed: bool) {
        let (Some(manifest), Some(imported)) = (&self.manifest, &self.imported) else { return };
        let entry = HistoryEntry {
            libraryId: manifest.library_id.clone(),
            displayPath: imported.root.display_path.clone(),
            name: manifest.name.clone(),
            photoCount: manifest.photos.len() as u32,
            savedLabel,
        };
        match rememberAnalysis(entry) {
            Ok(entries) => self.history.entries = entries,
            Err(message) => self.notice = Some(crate::copy::historySaveFailed(&message)),
        }
        if !self.history.progressUnreadable && (analyzed || !self.history.active) {
            self.markProgressDirty();
        }
        self.history.active = true;
        self.writeProgressHistory();
    }

    pub(crate) fn canReanalyze(&self) -> bool {
        self.route == AppRoute::Groups && self.dialog.is_none() && !self.busy && self.library_stale.is_none()
            && self.manifest.as_ref().is_some_and(|album| !album.is_sample() && !album.photos.is_empty())
    }

    pub(super) fn reanalyze(&mut self) {
        if !self.canReanalyze() { return; }
        self.notice = None;
        self.writeProgressHistory();
        self.startNewAnalysis();
    }
}
