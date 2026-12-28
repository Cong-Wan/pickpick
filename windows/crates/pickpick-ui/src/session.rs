// version: 1.0
// author: wilbur
// decription: 七类页面的会话状态机

//! 按键先交给 `map_key` 和 `PressCommit`，再调用选片事务。
//! 这里不自己判断 A、D、方向键代表哪一个决定。
//! 示例图库发布预置分组，不调用分析 C ABI，也不调用回收站移动。
//! 已经导入的真实图库在确认清单后才调用 `IFileOperation`。

use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;

use pickpick_core::{
    apply_with_viewer, build_trash_publish, build_trash_restore, publish_if_valid, set_favorites_only,
    toggle_like_with_viewer, undo_with_viewer, AcceptedLibrary, AppDialog, AppRoute, Decision, Disposition, GroupKind,
    GroupingSnapshot, GroupingSource, LibraryManifest, LibraryMode, ModeContext, PhotoAsset, ReviewBook, ReviewGroup,
    SessionId, SessionTokens, TrashFileStatus, TrashPublishInput, TrashPublishPlan, TrashRestoreFileStatus,
    TrashRestoreInput, TrashRestorePlan, ViewerState,
};
use pickpick_ffi::{start_analysis, NativeAnalysis};
use pickpick_platform::{
    execute_recycle, probe_trash_child, refresh_directory, scan_directory, shell_recycle_move, shell_restore_recorded,
    system_folder_dialog, DirectoryIdentity, FileIdentity, ImportZone, ScanOptions, TrackedSource, TrashFileOutcome,
    TrashRoot, TrashTarget,
};
use pickpick_rules::{
    map_blank_click, map_key, DialogKind, InputAction, InputContext, LogicalKey, Modifiers, PressCommit, PressContext,
    ReviewKeyDecision, Route, TemplateSide,
};

use crate::canvas::{
    load_requested, CanvasView, DisplayRole, DisplaySource, OriginalRequestKey, TextureSlot, ZOOM_STEP,
};
use crate::copy::{DROP_EMPTY, DROP_FOLDER, DROP_ONE, DROP_UNREADABLE, SAMPLE_MARK_ONLY};
use crate::samples::{self, accepted, preset_snapshot, request_for};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ControlId {
    OpenFolder,
    Help,
    ResumeLibrary,
    Sample(String),
    ChoosePreview,
    ChoosePick,
    CancelDialog,
    CancelAnalysis,
    RetryAnalysis,
    Reimport,
    Back,
    SwitchPreview,
    SwitchPick,
    SelectDay(String),
    OpenGroup(String),
    TrashOpen,
    Decide(ReviewKeyDecision),
    Undo,
    ZoomIn,
    ZoomOut,
    Fit,
    Rotate,
    SetSource(DisplaySource),
    ToggleLike,
    ToggleFavorites,
    MovePhoto(i32),
    Template(TemplateSide),
    TrashToggle(String),
    TrashClear(String),
    TrashClearSelected,
    TrashConfirmRequest,
    TrashExecute,
    TrashRestore,
    TrashDismiss,
    ShowAllPhotos,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShellEffect {
    None,
    PickFolder,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FailureState {
    pub message: String,
    pub input_changed: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashRow {
    pub photo_id: String,
    pub display_name: String,
    pub group_title: String,
    pub file_count: usize,
    pub conflict: bool,
    pub residual: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrashPhase {
    Manifest,
    Confirm,
    Executing,
    Result,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashUi {
    pub day_key: String,
    pub manifest_id: SessionId,
    pub operation_id: SessionId,
    pub rows: Vec<TrashRow>,
    pub selected: BTreeSet<String>,
    pub phase: TrashPhase,
    pub moved_files: usize,
    pub result_lines: Vec<String>,
    pub restore_lines: Vec<String>,
    pub recorded: Vec<RecordedTrashItem>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecordedTrashItem {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub recycle_path: Option<String>,
}

#[derive(Clone, Debug)]
struct ImportedFolder {
    folder: PathBuf,
    root: DirectoryIdentity,
    sources: Vec<TrackedSource>,
}

#[derive(Clone, Debug)]
struct PreDeleteState {
    manifest: LibraryManifest,
    snapshot: Option<GroupingSnapshot>,
    reviews: ReviewBook,
    revision: SessionId,
}

#[derive(Clone, Debug, PartialEq)]
struct SlotPlan {
    key: OriginalRequestKey,
    photo: PhotoAsset,
    source: DisplaySource,
}

pub struct Shell {
    pub route: AppRoute,
    pub dialog: Option<AppDialog>,
    pub notice: Option<String>,
    pub manifest: Option<LibraryManifest>,
    pub candidate: Option<LibraryManifest>,
    pub revision: SessionId,
    pub import_id: Option<SessionId>,
    pub request_id: Option<SessionId>,
    pub dialog_id: Option<SessionId>,
    pub reviews: ReviewBook,
    pub snapshot: Option<GroupingSnapshot>,
    pub selected_day: Option<String>,
    pub selected_group: Option<String>,
    pub viewer: ViewerState,
    pub canvas: CanvasView,
    pub source: DisplaySource,
    pub slots: [TextureSlot; 2],
    pub failure: Option<FailureState>,
    pub trash: Option<TrashUi>,
    pub keep_both_left: Option<String>,
    pub keep_both_right: Option<String>,
    pub auto_kept_name: Option<String>,
    pub show_auto_kept: bool,
    pub busy: bool,
    pub restore_pick: bool,
    pub analysis_calls: u32,
    pub analysis_days: u64,
    pub analysis_photos: u64,
    pub analysis_pairs: u64,
    pub analysis_compared: u64,
    press: PressCommit,
    effect: ShellEffect,
    id_clock: u128,
    last_control: Option<(ControlId, u128)>,
    rotations: Vec<(String, i32)>,
    group_rotations: Vec<(String, i32)>,
    imported: Option<ImportedFolder>,
    pending_import: Option<ImportedFolder>,
    pre_delete: Option<PreDeleteState>,
    analysis: Option<NativeAnalysis>,
}

impl Default for Shell {
    fn default() -> Self {
        Self::new()
    }
}

impl Shell {
    pub fn new() -> Self {
        Self {
            route: AppRoute::Home,
            dialog: None,
            notice: None,
            manifest: None,
            candidate: None,
            revision: SessionId(0),
            import_id: None,
            request_id: None,
            dialog_id: None,
            reviews: ReviewBook::default(),
            snapshot: None,
            selected_day: None,
            selected_group: None,
            viewer: ViewerState::default(),
            canvas: CanvasView::default(),
            source: DisplaySource::Jpeg,
            slots: [TextureSlot::default(), TextureSlot::default()],
            failure: None,
            trash: None,
            keep_both_left: None,
            keep_both_right: None,
            auto_kept_name: None,
            show_auto_kept: false,
            busy: false,
            restore_pick: false,
            analysis_calls: 0,
            analysis_days: 0,
            analysis_photos: 0,
            analysis_pairs: 0,
            analysis_compared: 0,
            press: PressCommit::default(),
            effect: ShellEffect::None,
            id_clock: 0,
            last_control: None,
            rotations: Vec::new(),
            group_rotations: Vec::new(),
            imported: None,
            pending_import: None,
            pre_delete: None,
            analysis: None,
        }
    }

    pub fn can_recycle(&self) -> bool {
        self.imported.is_some() && !self.is_sample()
    }

    pub fn tokens(&self) -> SessionTokens {
        SessionTokens {
            import_id: self.import_id,
            request_id: self.request_id,
            library_id: self.manifest.as_ref().map(|item| item.library_id.clone()),
            revision: Some(self.revision),
            dialog_id: self.dialog_id,
        }
    }

    pub fn take_effect(&mut self) -> ShellEffect {
        std::mem::replace(&mut self.effect, ShellEffect::None)
    }

    pub fn close_window(&mut self) {
        self.dialog = None;
        self.candidate = None;
        self.failure = None;
        self.trash = None;
        self.busy = false;
        self.keep_both_left = None;
        self.keep_both_right = None;
        self.request_id = None;
    }

    pub fn on_key(&mut self, key: LogicalKey, modifiers: Modifiers, repeat: bool, pressed: bool) {
        let context = self.input_context();
        let recorded = self.press_context();
        if pressed {
            if repeat {
                if let Some(action) = self.press.key_repeat(&recorded) {
                    self.apply_input(action);
                }
                return;
            }
            let Some(action) = map_key(&context, key, modifiers, false) else {
                self.press.begin(recorded);
                return;
            };
            if let Some(commit) = self.press.key_down(recorded, action) {
                self.apply_input(commit);
            }
        } else if let Some(action) = self.press.key_up(&recorded) {
            self.apply_input(action);
        }
    }

    pub fn on_blank(&mut self) {
        if let Some(action) = map_blank_click(&self.input_context()) {
            self.apply_input(action);
        }
    }

    pub fn on_canvas_double_click(&mut self, photo_id: &str) {
        match self.route {
            AppRoute::Preview => {
                if self.viewer.photo_id.as_deref() == Some(photo_id) {
                    self.apply_input(InputAction::ToggleLike);
                }
            }
            AppRoute::Review => {
                if !self.is_comparing() && self.head_ids().first().map(String::as_str) == Some(photo_id) {
                    self.apply_input(InputAction::Decide(ReviewKeyDecision::LikeAndKeep));
                }
            }
            _ => {}
        }
    }

    pub fn on_control(&mut self, id: ControlId, millis: u128) {
        if let Some((previous, at)) = &self.last_control {
            if previous == &id && millis.saturating_sub(*at) < 300 {
                self.press.note_extra_click();
                self.last_control = Some((id, millis));
                return;
            }
        }
        self.last_control = Some((id.clone(), millis));
        self.activate(id);
    }

    pub fn accept_drop(&mut self, paths: &[PathBuf]) {
        if self.dialog.is_some() || self.busy {
            return;
        }
        if paths.len() != 1 {
            self.notice = Some(DROP_ONE.to_string());
            return;
        }
        if !paths[0].is_dir() {
            self.notice = Some(DROP_FOLDER.to_string());
            return;
        }
        self.import_path(&paths[0]);
    }

    pub fn complete_folder_pick(&mut self) {
        if self.dialog.is_some() || self.busy {
            return;
        }
        match system_folder_dialog() {
            Ok(Some(path)) => self.import_path(&path),
            Ok(None) => {}
            Err(error) => self.notice = Some(error.message),
        }
    }

    pub fn pump(&mut self) {
        if self.route != AppRoute::Analysis {
            self.stop_analysis();
            return;
        }
        self.analysis_calls += 1;
        if self.analysis.is_none() {
            let Some(manifest) = self.manifest.clone() else {
                self.fail_analysis("没有可分析的图库".to_string());
                return;
            };
            match start_analysis(&manifest) {
                Ok(job) => self.analysis = Some(job),
                Err(message) => self.fail_analysis(message),
            }
            return;
        }
        let progress = self.analysis.as_ref().map(NativeAnalysis::poll);
        if let Some(progress) = progress {
            self.analysis_days = progress.days;
            self.analysis_photos = progress.photos;
            self.analysis_pairs = progress.pairs;
            self.analysis_compared = progress.compared;
            if progress.done {
                self.finish_analysis();
            }
        }
    }

    pub fn photo(&self, id: &str) -> Option<&PhotoAsset> {
        self.manifest
            .as_ref()
            .and_then(|manifest| manifest.photos.iter().find(|photo| photo.id == id))
    }

    pub fn display_name(&self, id: &str) -> String {
        self.photo(id).map(|photo| photo.display_name.clone()).unwrap_or_else(|| id.to_string())
    }

    pub fn rotation_degrees(&self, photo_id: &str) -> i32 {
        if self.is_comparing() {
            if let Some(group) = self.selected_group.as_deref() {
                return self
                    .group_rotations
                    .iter()
                    .find(|(id, _)| id == group)
                    .map(|(_, degrees)| *degrees)
                    .unwrap_or(0);
            }
        }
        self.rotations
            .iter()
            .find(|(id, _)| id == photo_id)
            .map(|(_, degrees)| *degrees)
            .unwrap_or(0)
    }

    pub fn is_sample(&self) -> bool {
        self.manifest.as_ref().map(|item| item.is_sample()).unwrap_or(false)
    }

    pub fn is_comparing(&self) -> bool {
        let Some(group) = self.current_group() else {
            return false;
        };
        group.kind == GroupKind::Similar && self.reviews.pending(&group).len() >= 2
    }

    pub fn current_group(&self) -> Option<ReviewGroup> {
        let snapshot = self.snapshot.as_ref()?;
        let day_key = self.selected_day.as_deref()?;
        let group_id = self.selected_group.as_deref()?;
        let day = snapshot.days.iter().find(|day| day.day_key == day_key)?;
        day.groups()
            .into_iter()
            .find(|group| group.group_id == group_id)
            .map(|group| group.to_review_group())
    }

    pub fn preview_order(&self) -> Vec<String> {
        self.manifest
            .as_ref()
            .map(|manifest| manifest.photos.iter().map(|photo| photo.id.clone()).collect())
            .unwrap_or_default()
    }

    pub fn shown_preview_ids(&self) -> Vec<String> {
        self.reviews.preview_ids(&self.preview_order(), self.viewer.favorites_only)
    }

    pub fn input_context(&self) -> InputContext {
        InputContext {
            route: rules_route(self.route),
            dialog: self.rules_dialog(),
            comparing: self.is_comparing(),
            can_undo: self.can_undo(),
            has_progress: self.route == AppRoute::Analysis || self.busy,
        }
    }

    fn import_path(&mut self, path: &std::path::Path) {
        self.busy = true;
        let scanned = scan_directory(path, &ScanOptions::with_zone(ImportZone::capture()));
        self.busy = false;
        match scanned {
            Ok(library) if library.manifest.photos.is_empty() => {
                self.notice = Some(DROP_EMPTY.to_string());
            }
            Ok(library) => {
                self.pending_import = Some(ImportedFolder {
                    folder: path.to_path_buf(),
                    root: library.root.clone(),
                    sources: library.sources,
                });
                self.present_candidate(library.manifest);
            }
            Err(error) => {
                self.notice = Some(if error.code == 2 {
                    error.message
                } else {
                    DROP_UNREADABLE.to_string()
                });
            }
        }
    }

    fn present_candidate(&mut self, manifest: LibraryManifest) {
        let import_id = self.next_id();
        self.import_id = Some(import_id);
        self.dialog_id = Some(import_id);
        self.candidate = Some(manifest);
        self.dialog = Some(AppDialog::Mode(ModeContext::Candidate { import_id }));
        self.route = AppRoute::Home;
        self.notice = None;
    }

    fn next_id(&mut self) -> SessionId {
        self.id_clock += 1;
        SessionId(self.id_clock)
    }

    fn activate(&mut self, id: ControlId) {
        match id {
            ControlId::OpenFolder => self.effect = ShellEffect::PickFolder,
            ControlId::Help => self.apply_input(InputAction::Help),
            ControlId::ResumeLibrary => self.resume_library(),
            ControlId::Sample(sample_id) => self.open_sample(&sample_id),
            ControlId::ChoosePreview => self.choose(LibraryMode::Preview),
            ControlId::ChoosePick => self.choose(LibraryMode::Pick),
            ControlId::CancelDialog => self.apply_input(InputAction::DismissDialog),
            ControlId::CancelAnalysis => self.apply_input(InputAction::Cancel),
            ControlId::RetryAnalysis => self.retry(),
            ControlId::Reimport => self.effect = ShellEffect::PickFolder,
            ControlId::Back => self.apply_input(InputAction::Back),
            ControlId::SwitchPreview => self.switch_mode(LibraryMode::Preview),
            ControlId::SwitchPick => self.switch_mode(LibraryMode::Pick),
            ControlId::SelectDay(day) => {
                if self.snapshot.as_ref().map(|item| item.days.iter().any(|entry| entry.day_key == day)) == Some(true) {
                    self.selected_day = Some(day);
                    self.selected_group = None;
                }
            }
            ControlId::OpenGroup(group_id) => self.open_group(&group_id),
            ControlId::TrashOpen => self.open_trash(),
            ControlId::Decide(decision) => self.apply_input(InputAction::Decide(decision)),
            ControlId::Undo => self.apply_input(InputAction::Undo),
            ControlId::ZoomIn => self.apply_input(InputAction::ZoomIn),
            ControlId::ZoomOut => self.apply_input(InputAction::ZoomOut),
            ControlId::Fit => self.apply_input(InputAction::Fit),
            ControlId::Rotate => self.rotate(),
            ControlId::SetSource(source) => self.set_source(source),
            ControlId::ToggleLike => self.apply_input(InputAction::ToggleLike),
            ControlId::ToggleFavorites => self.toggle_favorites(),
            ControlId::MovePhoto(delta) => self.apply_input(InputAction::MovePhoto { delta }),
            ControlId::Template(side) => self.apply_input(InputAction::ChooseTemplate(side)),
            ControlId::TrashToggle(photo_id) => self.toggle_trash(&photo_id),
            ControlId::TrashClear(photo_id) => {
                self.reviews.clear_delete_mark(&photo_id);
                self.rebuild_trash();
            }
            ControlId::TrashClearSelected => {
                let ids: Vec<String> = self
                    .trash
                    .as_ref()
                    .map(|trash| trash.selected.iter().cloned().collect())
                    .unwrap_or_default();
                self.reviews.clear_selected_delete_marks(&ids);
                self.rebuild_trash();
            }
            ControlId::TrashConfirmRequest => self.trash_confirm(),
            ControlId::TrashExecute => self.trash_execute(),
            ControlId::TrashRestore => self.trash_restore(),
            ControlId::TrashDismiss => self.apply_input(InputAction::TrashDismissResult),
            ControlId::ShowAllPhotos => {
                set_favorites_only(false, &self.preview_order(), &mut self.viewer, &self.reviews);
                self.sync_slots();
            }
        }
    }

    fn apply_input(&mut self, action: InputAction) {
        match action {
            InputAction::OpenFolder => self.effect = ShellEffect::PickFolder,
            InputAction::Undo => self.undo(),
            InputAction::Back => self.back(),
            InputAction::Help => {
                if self.dialog.is_none() && self.route != AppRoute::Buffer {
                    self.dialog = Some(AppDialog::Shortcuts);
                }
            }
            InputAction::Cancel => self.cancel(),
            InputAction::DismissDialog => self.dismiss_dialog(),
            InputAction::ZoomIn => {
                self.canvas.zoom_by(ZOOM_STEP);
                self.sync_slots();
            }
            InputAction::ZoomOut => {
                self.canvas.zoom_by(-ZOOM_STEP);
                self.sync_slots();
            }
            InputAction::Fit => {
                self.canvas.fit();
                self.sync_slots();
            }
            InputAction::MovePhoto { delta } => self.move_photo(delta),
            InputAction::ToggleLike => self.toggle_like(),
            InputAction::Decide(decision) => self.decide(decision),
            InputAction::ChooseTemplate(side) => self.choose_template(side),
            InputAction::TrashBackToManifest => {
                let ids = self.trash.as_ref().map(|trash| (trash.manifest_id, trash.operation_id));
                if let Some((manifest_id, operation_id)) = ids {
                    if let Some(trash) = &mut self.trash {
                        trash.phase = TrashPhase::Manifest;
                    }
                    self.dialog = Some(AppDialog::TrashManifest { manifest_id, operation_id });
                }
            }
            InputAction::TrashDismissResult => {
                self.trash = None;
                self.dialog = None;
            }
        }
    }

    fn open_sample(&mut self, id: &str) {
        if self.busy || self.dialog.is_some() {
            return;
        }
        if self.manifest.as_ref().and_then(|item| item.sample_id.as_deref()) == Some(id) {
            self.route = AppRoute::Home;
            self.open_current_mode();
            return;
        }
        self.pending_import = None;
        match samples::load_sample(id) {
            Ok(manifest) => self.present_candidate(manifest),
            Err(message) => self.notice = Some(message),
        }
    }

    fn choose(&mut self, mode: LibraryMode) {
        let candidate = matches!(self.dialog, Some(AppDialog::Mode(ModeContext::Candidate { .. })));
        if candidate && !self.accept_candidate() {
            return;
        }
        if !candidate {
            self.dialog = None;
        }
        if self.manifest.is_none() {
            return;
        }
        match mode {
            LibraryMode::Preview => self.enter_preview(),
            LibraryMode::Pick => self.enter_pick(),
        }
    }

    fn accept_candidate(&mut self) -> bool {
        let Some(manifest) = self.candidate.take() else {
            return false;
        };
        self.revision = self.next_id();
        self.reviews = ReviewBook::default();
        self.snapshot = None;
        self.selected_day = None;
        self.selected_group = None;
        self.viewer = ViewerState::default();
        self.canvas = CanvasView::default();
        self.source = DisplaySource::Jpeg;
        self.slots = [TextureSlot::default(), TextureSlot::default()];
        self.failure = None;
        self.trash = None;
        self.rotations.clear();
        self.group_rotations.clear();
        self.auto_kept_name = None;
        self.show_auto_kept = false;
        self.dialog = None;
        self.pre_delete = None;
        self.imported = self.pending_import.take();
        self.manifest = Some(manifest);
        if self.is_sample() {
            self.imported = None;
        }
        true
    }

    fn enter_preview(&mut self) {
        self.route = AppRoute::Preview;
        self.restore_pick = false;
        self.dialog = None;
        let order = self.preview_order();
        pickpick_core::sync_viewer(&order, &mut self.viewer, &self.reviews);
        if self.viewer.photo_id.is_none() {
            self.viewer.photo_id = order.first().cloned();
            self.viewer.index = if order.is_empty() { None } else { Some(0) };
        }
        self.canvas.fit();
        self.sync_slots();
    }

    fn enter_pick(&mut self) {
        self.restore_pick = true;
        if self.is_sample() {
            self.publish_sample();
            return;
        }
        self.stop_analysis();
        self.analysis_days = 0;
        self.analysis_photos = 0;
        self.analysis_pairs = 0;
        self.analysis_compared = 0;
        self.request_id = Some(self.next_id());
        self.route = AppRoute::Analysis;
        self.failure = None;
        self.dialog = None;
    }

    fn stop_analysis(&mut self) {
        if let Some(job) = self.analysis.take() {
            job.cancel();
        }
    }

    fn fail_analysis(&mut self, message: String) {
        self.stop_analysis();
        self.route = AppRoute::Failure;
        self.failure = Some(FailureState {
            message,
            input_changed: false,
        });
    }

    fn finish_analysis(&mut self) {
        let Some(job) = self.analysis.take() else {
            return;
        };
        let Some(manifest) = self.manifest.clone() else {
            self.fail_analysis("没有可分析的图库".to_string());
            return;
        };
        let request_id = self.request_id.unwrap_or_else(|| self.next_id());
        self.request_id = Some(request_id);
        let snapshot = match job.snapshot(&manifest, request_id, self.revision) {
            Ok(snapshot) => snapshot,
            Err(message) => {
                self.fail_analysis(message);
                return;
            }
        };
        let request = request_for(&manifest, request_id, self.revision);
        let library = accepted(&manifest, self.revision);
        let mut current = self.snapshot.clone().unwrap_or_else(|| snapshot.clone());
        if let Err(message) = publish_if_valid(&mut current, snapshot, &request, &library, GroupingSource::Similarity) {
            self.fail_analysis(message);
            return;
        }
        self.snapshot = Some(current);
        self.route = AppRoute::Groups;
        if self.selected_day.is_none() {
            self.selected_day = self.snapshot.as_ref().and_then(|item| item.days.first().map(|day| day.day_key.clone()));
        }
    }

    fn publish_sample(&mut self) {
        let Some(manifest) = self.manifest.clone() else {
            return;
        };
        let request_id = self.next_id();
        self.request_id = Some(request_id);
        match preset_snapshot(&manifest, request_id, self.revision) {
            Ok(snapshot) => {
                let request = request_for(&manifest, request_id, self.revision);
                let library = accepted(&manifest, self.revision);
                let mut current = self.snapshot.clone().unwrap_or_else(|| snapshot.clone());
                if let Err(message) = publish_if_valid(
                    &mut current,
                    snapshot,
                    &request,
                    &library,
                    GroupingSource::Sample,
                ) {
                    self.route = AppRoute::Failure;
                    self.failure = Some(FailureState {
                        message,
                        input_changed: false,
                    });
                    return;
                }
                self.snapshot = Some(current);
                self.route = AppRoute::Groups;
                if self.selected_day.is_none() {
                    self.selected_day = self.snapshot.as_ref().and_then(|item| item.days.first().map(|day| day.day_key.clone()));
                }
            }
            Err(message) => {
                self.route = AppRoute::Failure;
                self.failure = Some(FailureState {
                    message,
                    input_changed: false,
                });
            }
        }
    }

    fn resume_library(&mut self) {
        if self.manifest.is_none() || self.dialog.is_some() || self.busy || self.route != AppRoute::Home {
            return;
        }
        if self.restore_pick {
            if self.snapshot.is_some() {
                self.route = AppRoute::Groups;
            } else {
                self.enter_pick();
            }
        } else {
            self.enter_preview();
        }
    }

    fn switch_mode(&mut self, mode: LibraryMode) {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Groups | AppRoute::Review | AppRoute::Buffer) {
            return;
        }
        match mode {
            LibraryMode::Preview => self.enter_preview(),
            LibraryMode::Pick => {
                if self.snapshot.is_some() {
                    self.restore_pick = true;
                    self.route = AppRoute::Groups;
                    self.dialog = None;
                } else {
                    self.enter_pick();
                }
            }
        }
    }

    fn open_group(&mut self, group_id: &str) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let Some(day_key) = self.selected_day.clone() else {
            return;
        };
        let Some(day) = snapshot.days.into_iter().find(|day| day.day_key == day_key) else {
            return;
        };
        let Some(group) = day.groups().into_iter().find(|group| group.group_id == group_id) else {
            return;
        };
        let review = group.to_review_group();
        self.selected_group = Some(group_id.to_string());
        self.show_auto_kept = false;
        self.auto_kept_name = None;
        self.canvas.fit();
        if self.reviews.pending(&review).is_empty() {
            self.route = AppRoute::Buffer;
        } else {
            self.route = AppRoute::Review;
        }
        self.sync_slots();
    }

    fn decide(&mut self, decision: ReviewKeyDecision) {
        if self.route != AppRoute::Review {
            return;
        }
        let Some(group) = self.current_group() else {
            return;
        };
        let decision = to_decision(decision);
        if decision == Decision::KeepBoth {
            if let Some(prompt) = self.reviews.begin_keep_both(&group) {
                self.keep_both_left = Some(prompt.left.clone());
                self.keep_both_right = Some(prompt.right.clone());
                self.dialog = Some(AppDialog::Template {
                    left: prompt.left,
                    right: prompt.right,
                });
                return;
            }
        }
        self.apply_decision(decision, None);
    }

    fn choose_template(&mut self, side: TemplateSide) {
        if self.current_group().is_none() {
            return;
        }
        let (Some(left), Some(right)) = (self.keep_both_left.clone(), self.keep_both_right.clone()) else {
            return;
        };
        let template = match side {
            TemplateSide::Left => left,
            TemplateSide::Right => right,
        };
        self.dialog = None;
        self.keep_both_left = None;
        self.keep_both_right = None;
        self.apply_decision(Decision::KeepBoth, Some(template));
    }

    fn apply_decision(&mut self, decision: Decision, template: Option<String>) {
        let Some(group) = self.current_group() else {
            return;
        };
        let order = self.preview_order();
        let outcome = apply_with_viewer(
            &mut self.reviews,
            decision,
            &group,
            template.as_deref(),
            &order,
            &mut self.viewer,
        );
        let Some(outcome) = outcome else {
            return;
        };
        self.show_auto_kept = outcome.show_auto_kept_hint;
        self.auto_kept_name = outcome.auto_kept.as_ref().map(|id| self.display_name(id));
        self.canvas.fit();
        if self.reviews.pending(&group).is_empty() {
            self.route = AppRoute::Buffer;
        }
        self.sync_slots();
    }

    fn undo(&mut self) {
        if !matches!(self.route, AppRoute::Review | AppRoute::Buffer) {
            return;
        }
        let Some(group) = self.current_group() else {
            return;
        };
        let order = self.preview_order();
        if !undo_with_viewer(&mut self.reviews, &group, &order, &mut self.viewer) {
            return;
        }
        self.show_auto_kept = false;
        if self.route == AppRoute::Buffer && !self.reviews.pending(&group).is_empty() {
            self.route = AppRoute::Review;
        }
        self.canvas.fit();
        self.sync_slots();
    }

    fn toggle_like(&mut self) {
        if self.route != AppRoute::Preview {
            return;
        }
        let Some(id) = self.viewer.photo_id.clone() else {
            return;
        };
        let order = self.preview_order();
        toggle_like_with_viewer(&id, &order, &mut self.viewer, &mut self.reviews);
        self.sync_slots();
    }

    fn toggle_favorites(&mut self) {
        if self.route != AppRoute::Preview {
            return;
        }
        let order = self.preview_order();
        set_favorites_only(!self.viewer.favorites_only, &order, &mut self.viewer, &self.reviews);
        self.sync_slots();
    }

    fn move_photo(&mut self, delta: i32) {
        if self.route != AppRoute::Preview {
            return;
        }
        let ids = self.shown_preview_ids();
        if ids.is_empty() {
            return;
        }
        let current = self
            .viewer
            .photo_id
            .as_ref()
            .and_then(|id| ids.iter().position(|item| item == id))
            .unwrap_or(0) as i32;
        let next = (current + delta).clamp(0, ids.len() as i32 - 1) as usize;
        self.viewer.photo_id = Some(ids[next].clone());
        self.viewer.index = Some(next);
        self.canvas.fit();
        self.sync_slots();
    }

    fn rotate(&mut self) {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Review) {
            return;
        }
        let next = if self.is_comparing() {
            let Some(group) = self.selected_group.clone() else {
                return;
            };
            let next = (self.rotation_degrees(&group) + 90).rem_euclid(360);
            self.group_rotations.retain(|(id, _)| id != &group);
            self.group_rotations.push((group, next));
            next
        } else if let Some(id) = self.canvas_photo_id() {
            let next = (self.rotation_degrees(&id) + 90).rem_euclid(360);
            self.rotations.retain(|(photo, _)| photo != &id);
            self.rotations.push((id, next));
            next
        } else {
            return;
        };
        self.canvas.rotation_degrees = next;
        self.canvas.fit();
        self.sync_slots();
    }

    fn set_source(&mut self, source: DisplaySource) {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Review) {
            return;
        }
        let Some(id) = self.canvas_photo_id() else {
            return;
        };
        let Some(photo) = self.photo(&id).cloned() else {
            return;
        };
        if fixed_source(&photo).is_some() {
            return;
        }
        self.source = source;
        self.sync_slots();
    }

    fn back(&mut self) {
        match self.route {
            AppRoute::Review | AppRoute::Buffer => {
                self.route = AppRoute::Groups;
                self.dialog = None;
            }
            AppRoute::Groups | AppRoute::Preview => self.route = AppRoute::Home,
            AppRoute::Failure => {
                self.failure = None;
                if self.restore_pick && self.snapshot.is_some() {
                    self.route = AppRoute::Groups;
                } else if self.manifest.is_some() {
                    self.enter_preview();
                } else {
                    self.route = AppRoute::Home;
                }
            }
            AppRoute::Home | AppRoute::Analysis => {}
        }
    }

    fn cancel(&mut self) {
        if self.candidate.is_some() {
            self.candidate = None;
            self.dialog = None;
            self.busy = false;
            self.route = AppRoute::Home;
            return;
        }
        if self.route == AppRoute::Analysis || self.busy {
            self.stop_analysis();
            self.busy = false;
            self.request_id = None;
            self.route = AppRoute::Home;
            self.open_current_mode();
        }
    }

    fn dismiss_dialog(&mut self) {
        match &self.dialog {
            Some(AppDialog::Mode(ModeContext::Candidate { .. })) => {
                self.candidate = None;
                self.dialog = None;
            }
            Some(AppDialog::Template { .. }) => {
                self.keep_both_left = None;
                self.keep_both_right = None;
                self.dialog = None;
            }
            Some(AppDialog::TrashManifest { .. }) | Some(AppDialog::TrashConfirm { .. }) => {
                self.trash = None;
                self.dialog = None;
            }
            Some(AppDialog::TrashResult { .. }) => {
                self.trash = None;
                self.dialog = None;
            }
            Some(AppDialog::TrashExecuting { .. }) => {}
            _ => self.dialog = None,
        }
    }

    fn retry(&mut self) {
        if self.route != AppRoute::Failure || self.busy {
            return;
        }
        if self.is_sample() {
            self.publish_sample();
            return;
        }
        self.enter_pick();
    }

    fn open_current_mode(&mut self) {
        let Some(library_id) = self.manifest.as_ref().map(|manifest| manifest.library_id.clone()) else {
            return;
        };
        let dialog_id = self.next_id();
        self.dialog_id = Some(dialog_id);
        self.dialog = Some(AppDialog::Mode(ModeContext::Current {
            library_id,
            revision: self.revision,
            dialog_id,
        }));
    }

    fn open_trash(&mut self) {
        if self.dialog.is_some() || self.busy || self.route != AppRoute::Groups {
            return;
        }
        if self.manifest.is_none() {
            return;
        }
        if self.is_sample() {
            self.notice = Some(SAMPLE_MARK_ONLY.to_string());
            return;
        }
        self.rebuild_trash();
        let Some(trash) = self.trash.clone() else {
            return;
        };
        self.dialog = Some(AppDialog::TrashManifest {
            manifest_id: trash.manifest_id,
            operation_id: trash.operation_id,
        });
    }

    fn rebuild_trash(&mut self) {
        if self.is_sample() {
            self.trash = None;
            return;
        }
        let Some(day_key) = self.selected_day.clone() else {
            return;
        };
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let Some(day) = snapshot.days.into_iter().find(|day| day.day_key == day_key) else {
            return;
        };
        let mut rows = Vec::new();
        for group in day.groups() {
            let title = if group.kind == GroupKind::Similar {
                "相似照片".to_string()
            } else {
                "正常照片".to_string()
            };
            for id in &group.member_ids {
                let state = self.reviews.photo(id);
                if state.disposition != Disposition::Deleted {
                    continue;
                }
                let photo = self.photo(id);
                let file_count = photo.map(|item| item.files.len()).unwrap_or(0);
                rows.push(TrashRow {
                    photo_id: id.clone(),
                    display_name: self.display_name(id),
                    group_title: title.clone(),
                    file_count,
                    conflict: state.liked,
                    residual: false,
                });
            }
        }
        let selected = self
            .trash
            .as_ref()
            .map(|trash| {
                trash
                    .selected
                    .iter()
                    .filter(|id| rows.iter().any(|row| row.photo_id == **id && !row.conflict))
                    .cloned()
                    .collect()
            })
            .unwrap_or_default();
        let previous = self.trash.clone();
        let (manifest_id, operation_id, phase) = previous
            .as_ref()
            .map(|trash| (trash.manifest_id, trash.operation_id, trash.phase))
            .unwrap_or_else(|| (self.next_id(), self.next_id(), TrashPhase::Manifest));
        self.trash = Some(TrashUi {
            day_key,
            manifest_id,
            operation_id,
            rows,
            selected,
            phase,
            moved_files: previous.as_ref().map(|trash| trash.moved_files).unwrap_or(0),
            result_lines: previous.as_ref().map(|trash| trash.result_lines.clone()).unwrap_or_default(),
            restore_lines: previous.as_ref().map(|trash| trash.restore_lines.clone()).unwrap_or_default(),
            recorded: previous.as_ref().map(|trash| trash.recorded.clone()).unwrap_or_default(),
        });
    }

    fn toggle_trash(&mut self, photo_id: &str) {
        let Some(trash) = &mut self.trash else {
            return;
        };
        if trash.phase != TrashPhase::Manifest {
            return;
        }
        let Some(row) = trash.rows.iter().find(|row| row.photo_id == photo_id) else {
            return;
        };
        if row.conflict {
            return;
        }
        if !trash.selected.insert(photo_id.to_string()) {
            trash.selected.remove(photo_id);
        }
    }

    fn trash_confirm(&mut self) {
        let Some(trash) = &mut self.trash else {
            return;
        };
        if trash.selected.is_empty() {
            return;
        }
        trash.phase = TrashPhase::Confirm;
        let manifest_id = trash.manifest_id;
        let operation_id = trash.operation_id;
        self.dialog = Some(AppDialog::TrashConfirm { manifest_id, operation_id });
    }

    fn trash_execute(&mut self) {
        let Some(trash) = self.trash.clone() else {
            return;
        };
        if trash.phase != TrashPhase::Confirm {
            return;
        }
        let manifest_id = trash.manifest_id;
        let operation_id = trash.operation_id;
        if self.is_sample() || self.imported.is_none() {
            self.finish_trash_result(manifest_id, operation_id, 0, Vec::new(), Vec::new());
            return;
        }
        let imported = self.imported.clone().expect("imported");
        let Some(manifest) = self.manifest.clone() else {
            self.finish_trash_result(manifest_id, operation_id, 0, Vec::new(), Vec::new());
            return;
        };
        let targets = trash_targets(&manifest, &imported, &trash.selected, &self.reviews);
        let current = match refresh_directory(&imported.root.open_path) {
            Ok(directory) => directory,
            Err(error) => {
                self.finish_trash_result(manifest_id, operation_id, 0, vec![error.message], Vec::new());
                return;
            }
        };
        let mut observed = Vec::new();
        for target in &targets {
            match probe_trash_child(&imported.root, &target.relative_name) {
                Ok(item) => observed.push(item),
                Err(error) => {
                    self.finish_trash_result(manifest_id, operation_id, 0, vec![error.message], Vec::new());
                    return;
                }
            }
        }
        let execution = execute_recycle(
            &TrashRoot {
                identity: imported.root.identity(),
            },
            &targets,
            &current.identity(),
            &observed,
            shell_recycle_move,
        );
        let mut lines = Vec::new();
        if let Some(message) = &execution.preflight_failure {
            lines.push(message.clone());
        }
        let mut recorded = Vec::new();
        for file in &execution.files {
            lines.push(trash_line(file));
            if let TrashFileStatus::Moved { result_path, .. } = &file.status {
                recorded.push(RecordedTrashItem {
                    photo_id: file.photo_id.clone(),
                    display_name: file.display_name.clone(),
                    relative_name: file.relative_name.clone(),
                    original_path: file.original_path.clone(),
                    recycle_path: result_path.clone(),
                });
            }
        }
        if !execution.moved_relative_names.is_empty() {
            self.pre_delete = Some(PreDeleteState {
                manifest: manifest.clone(),
                snapshot: self.snapshot.clone(),
                reviews: self.reviews.clone(),
                revision: self.revision,
            });
            self.publish_after_delete(&imported, &manifest, &execution.moved_relative_names);
        }
        self.finish_trash_result(manifest_id, operation_id, execution.moved_relative_names.len(), lines, recorded);
    }

    fn trash_restore(&mut self) {
        let Some(trash) = self.trash.clone() else {
            return;
        };
        if trash.phase != TrashPhase::Result {
            return;
        }
        if trash.recorded.is_empty() {
            if let Some(trash) = &mut self.trash {
                trash.restore_lines = vec!["没有可放回的回收站记录".to_string()];
                trash.moved_files = 0;
            }
            return;
        }
        let mut lines = Vec::new();
        let mut restored = BTreeSet::new();
        for item in &trash.recorded {
            match shell_restore_recorded(&item.relative_name, &item.original_path, item.recycle_path.as_deref()) {
                TrashRestoreFileStatus::Restored => {
                    restored.insert(item.relative_name.clone());
                    lines.push(format!("已放回 {}", item.relative_name));
                }
                TrashRestoreFileStatus::Skipped { reason } => lines.push(format!("{}：{reason}", item.relative_name)),
                TrashRestoreFileStatus::Failed { message } => lines.push(message),
            }
        }
        if !restored.is_empty() {
            self.publish_after_restore(&restored);
        }
        if let Some(trash) = &mut self.trash {
            trash.restore_lines = lines;
            if restored.is_empty() {
                trash.moved_files = 0;
            }
        }
    }

    fn finish_trash_result(
        &mut self,
        manifest_id: SessionId,
        operation_id: SessionId,
        moved: usize,
        lines: Vec<String>,
        recorded: Vec<RecordedTrashItem>,
    ) {
        if let Some(trash) = &mut self.trash {
            trash.phase = TrashPhase::Result;
            trash.moved_files = moved;
            trash.result_lines = lines;
            trash.recorded = recorded;
        }
        self.dialog = Some(AppDialog::TrashResult { manifest_id, operation_id });
    }

    fn publish_after_delete(&mut self, imported: &ImportedFolder, old: &LibraryManifest, moved: &[String]) {
        let scanned = match scan_directory(&imported.folder, &ScanOptions::with_zone(ImportZone::capture())) {
            Ok(library) => library,
            Err(error) => {
                self.notice = Some(error.message);
                return;
            }
        };
        let new_revision = self.next_id();
        let operation_id = self.trash.as_ref().map(|trash| trash.operation_id).unwrap_or(new_revision);
        let pre = self.pre_delete.clone();
        let plan = build_trash_publish(&TrashPublishInput {
            operation_id,
            library_id: old.library_id.clone(),
            old_revision: pre.as_ref().map(|item| item.revision).unwrap_or(self.revision),
            old_root: old.root.clone(),
            old_manifest: old.clone(),
            old_photos: old.photos.clone(),
            old_snapshot: pre.as_ref().and_then(|item| item.snapshot.clone()),
            old_reviews: pre.as_ref().map(|item| item.reviews.clone()).unwrap_or_default(),
            scanned: scanned.manifest,
            moved_relative_names: moved.iter().cloned().collect(),
            new_revision,
        });
        match plan {
            TrashPublishPlan::Ready(published) => {
                self.notice = Some(published.note);
                self.manifest = Some(published.manifest);
                self.snapshot = Some(published.snapshot);
                self.reviews = published.reviews;
                self.revision = new_revision;
                if let Some(folder) = &mut self.imported {
                    folder.root = scanned.root;
                    folder.sources = scanned.sources;
                }
                self.keep_selected_day();
                self.slots = [TextureSlot::default(), TextureSlot::default()];
                self.sync_slots();
            }
            TrashPublishPlan::RootChanged { message } | TrashPublishPlan::Invalid { message, .. } => {
                self.notice = Some(message);
            }
        }
    }

    fn publish_after_restore(&mut self, restored: &BTreeSet<String>) {
        let Some(imported) = self.imported.clone() else {
            return;
        };
        let Some(pre) = self.pre_delete.clone() else {
            self.notice = Some("没有删除前的照片属性，未沿用显示名、拍摄时间和原图尺寸".to_string());
            return;
        };
        let scanned = match scan_directory(&imported.folder, &ScanOptions::with_zone(ImportZone::capture())) {
            Ok(library) => library,
            Err(error) => {
                self.notice = Some(error.message);
                return;
            }
        };
        let new_revision = self.next_id();
        let operation_id = self.trash.as_ref().map(|trash| trash.operation_id).unwrap_or(new_revision);
        let plan = build_trash_restore(&TrashRestoreInput {
            operation_id,
            library_id: pre.manifest.library_id.clone(),
            old_revision: pre.revision,
            old_root: pre.manifest.root.clone(),
            scanned: scanned.manifest,
            pre_delete_library: Some(AcceptedLibrary {
                manifest: pre.manifest.clone(),
                revision: pre.revision,
            }),
            pre_delete_snapshot: pre.snapshot.clone(),
            pre_delete_reviews: pre.reviews.clone(),
            pre_delete_photos: pre.manifest.photos.clone(),
            pre_delete_residual_photo_ids: BTreeSet::new(),
            pre_delete_note: None,
            restored_relative_names: restored.clone(),
            new_revision,
        });
        match plan {
            TrashRestorePlan::Ready(published) => {
                if !published.note.is_empty() {
                    self.notice = Some(published.note);
                }
                self.manifest = Some(published.manifest);
                self.snapshot = Some(published.snapshot);
                self.reviews = published.reviews;
                self.revision = new_revision;
                if let Some(folder) = &mut self.imported {
                    folder.root = scanned.root;
                    folder.sources = scanned.sources;
                }
                self.keep_selected_day();
                self.slots = [TextureSlot::default(), TextureSlot::default()];
                self.sync_slots();
            }
            TrashRestorePlan::Invalid { message } => self.notice = Some(message),
        }
    }

    fn keep_selected_day(&mut self) {
        let still = self.snapshot.as_ref().is_some_and(|snapshot| {
            self.selected_day
                .as_ref()
                .is_some_and(|day| snapshot.days.iter().any(|item| &item.day_key == day))
        });
        if !still {
            self.selected_day = self
                .snapshot
                .as_ref()
                .and_then(|snapshot| snapshot.days.first().map(|day| day.day_key.clone()));
            self.selected_group = None;
        }
    }

    fn can_undo(&self) -> bool {
        self.current_group()
            .map(|group| !self.reviews.group_review(&group.id).history.is_empty())
            .unwrap_or(false)
    }

    fn head_ids(&self) -> Vec<String> {
        self.current_group()
            .map(|group| self.reviews.pending(&group).into_iter().take(2).collect())
            .unwrap_or_default()
    }

    fn canvas_photo_id(&self) -> Option<String> {
        match self.route {
            AppRoute::Preview => self.viewer.photo_id.clone(),
            AppRoute::Review => self.head_ids().into_iter().next(),
            _ => None,
        }
    }

    fn press_context(&self) -> PressContext {
        PressContext {
            route: rules_route(self.route),
            dialog: self.rules_dialog(),
            library_id: self.manifest.as_ref().map(|item| item.library_id.clone()),
            revision: Some(self.revision.0.to_string()),
            group_id: self.selected_group.clone(),
            head_ids: self.head_ids(),
        }
    }

    fn rules_dialog(&self) -> Option<DialogKind> {
        let dialog = self.dialog.as_ref()?;
        Some(match dialog {
            AppDialog::Mode(ModeContext::Candidate { import_id }) => DialogKind::Mode {
                cancel_on_escape: self.busy,
                identity: import_id.0.to_string(),
            },
            AppDialog::Mode(ModeContext::Current { dialog_id, .. }) => DialogKind::Mode {
                cancel_on_escape: false,
                identity: dialog_id.0.to_string(),
            },
            AppDialog::Shortcuts => DialogKind::Shortcuts,
            AppDialog::Template { left, right } => DialogKind::Template {
                left: left.clone(),
                right: right.clone(),
            },
            AppDialog::TrashManifest { manifest_id, operation_id } => DialogKind::TrashManifest {
                manifest_id: manifest_id.0.to_string(),
                operation_id: operation_id.0.to_string(),
            },
            AppDialog::TrashConfirm { manifest_id, operation_id } => DialogKind::TrashConfirm {
                manifest_id: manifest_id.0.to_string(),
                operation_id: operation_id.0.to_string(),
            },
            AppDialog::TrashExecuting { manifest_id, operation_id } => DialogKind::TrashExecuting {
                manifest_id: manifest_id.0.to_string(),
                operation_id: operation_id.0.to_string(),
            },
            AppDialog::TrashResult { manifest_id, operation_id } => DialogKind::TrashResult {
                manifest_id: manifest_id.0.to_string(),
                operation_id: operation_id.0.to_string(),
            },
        })
    }

    fn sync_slots(&mut self) {
        let plan = self.slot_plan();
        for index in 0..2 {
            let Some(item) = plan[index].clone() else {
                self.slots[index].invalidate();
                continue;
            };
            let same = self.slots[index].key.as_ref() == Some(&item.key)
                && (self.slots[index].rgba.is_some() || self.slots[index].failure.is_some());
            if same {
                continue;
            }
            let loaded = load_requested(&item.photo, item.source, |path| {
                fs::read(path).map_err(|_| format!("无法读取 JPG 原图：{path}"))
            });
            self.slots[index].ensure(item.key, || loaded);
        }
    }

    fn slot_plan(&self) -> [Option<SlotPlan>; 2] {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Review) {
            return [None, None];
        }
        let ids = if self.route == AppRoute::Preview {
            self.viewer.photo_id.clone().into_iter().collect::<Vec<_>>()
        } else {
            self.head_ids()
        };
        let mut plan = [None, None];
        for (index, id) in ids.iter().take(2).enumerate() {
            let Some(photo) = self.photo(id).cloned() else {
                continue;
            };
            let source = effective_source(&photo, self.source);
            let role = if self.route == AppRoute::Review && self.is_comparing() {
                DisplayRole::Comparison
            } else {
                DisplayRole::Single
            };
            plan[index] = Some(SlotPlan {
                key: OriginalRequestKey {
                    revision: self.revision.0,
                    photo_id: id.clone(),
                    source,
                    role,
                },
                photo,
                source,
            });
        }
        plan
    }
}

fn trash_targets(
    manifest: &LibraryManifest,
    imported: &ImportedFolder,
    selected: &BTreeSet<String>,
    reviews: &ReviewBook,
) -> Vec<TrashTarget> {
    let mut targets = Vec::new();
    for photo in &manifest.photos {
        if !selected.contains(&photo.id) {
            continue;
        }
        let state = reviews.photo(&photo.id);
        for file in &photo.files {
            let tracked = imported.sources.iter().find(|source| source.relative_name == file.relative_name);
            let (identity, byte_size, modified, changed) = if let Some(source) = tracked {
                (source.identity, source.byte_size, source.modified, source.changed)
            } else {
                (
                    FileIdentity {
                        volume_serial: file.version.device,
                        file_id: u128::from(file.version.inode),
                    },
                    file.version.byte_size,
                    file.version.modified,
                    file.version.changed,
                )
            };
            targets.push(TrashTarget {
                photo_id: photo.id.clone(),
                display_name: photo.display_name.clone(),
                relative_name: file.relative_name.clone(),
                path: file.path.clone(),
                identity,
                byte_size,
                modified,
                changed,
                checked: true,
                still_deleted: state.disposition == Disposition::Deleted,
                liked: state.liked,
            });
        }
    }
    targets
}

fn trash_line(file: &TrashFileOutcome) -> String {
    match &file.status {
        TrashFileStatus::Moved { result_path, .. } => {
            if result_path.is_some() {
                format!("已移入 {}", file.relative_name)
            } else {
                format!("{}：已移入，但没有匹配到回收站项，请打开系统回收站核对", file.relative_name)
            }
        }
        TrashFileStatus::Failed { message } | TrashFileStatus::NeedsVerification { message } => message.clone(),
        TrashFileStatus::Unprocessed { reason } => format!("{}：{reason}", file.relative_name),
    }
}

fn rules_route(route: AppRoute) -> Route {
    match route {
        AppRoute::Home => Route::Home,
        AppRoute::Preview => Route::Preview,
        AppRoute::Groups => Route::Groups,
        AppRoute::Review => Route::Review,
        AppRoute::Buffer => Route::Buffer,
        AppRoute::Analysis => Route::Analysis,
        AppRoute::Failure => Route::Failure,
    }
}

fn to_decision(decision: ReviewKeyDecision) -> Decision {
    match decision {
        ReviewKeyDecision::Delete => Decision::Delete,
        ReviewKeyDecision::LikeAndKeep => Decision::LikeAndKeep,
        ReviewKeyDecision::Keep => Decision::Keep,
        ReviewKeyDecision::KeepLeft => Decision::KeepLeft,
        ReviewKeyDecision::KeepRight => Decision::KeepRight,
        ReviewKeyDecision::KeepBoth => Decision::KeepBoth,
        ReviewKeyDecision::DeleteBoth => Decision::DeleteBoth,
    }
}

fn fixed_source(photo: &PhotoAsset) -> Option<DisplaySource> {
    if photo.sample.is_some() {
        return Some(DisplaySource::Jpeg);
    }
    if photo.files.is_empty() {
        return None;
    }
    let has_raw = photo.files.iter().any(|file| file.kind == pickpick_core::FileKind::Raw);
    let has_other = photo.files.iter().any(|file| file.kind != pickpick_core::FileKind::Raw);
    match (has_other, has_raw) {
        (true, false) => Some(DisplaySource::Jpeg),
        (false, true) => Some(DisplaySource::Raw),
        _ => None,
    }
}

fn effective_source(photo: &PhotoAsset, requested: DisplaySource) -> DisplaySource {
    fixed_source(photo).unwrap_or(requested)
}

#[cfg(test)]
mod tests {
    use super::*;
    use pickpick_core::{CaptureTime, FileKind, FileVersion, SourceFile, TimeSource};

    fn press(shell: &mut Shell, key: LogicalKey, modifiers: Modifiers) {
        shell.on_key(key, modifiers, false, true);
        shell.on_key(key, modifiers, false, false);
    }

    fn source_file(path: &str, kind: FileKind) -> SourceFile {
        SourceFile {
            path: path.to_string(),
            relative_name: path.to_string(),
            kind,
            version: FileVersion {
                device: 1,
                inode: 1,
                file_type: 0,
                byte_size: 4,
                modified: None,
                changed: None,
            },
            content_version: 1,
            pixel_width: 0,
            pixel_height: 0,
            exif_orientation: 1,
        }
    }

    fn plain_photo(id: &str, name: &str) -> PhotoAsset {
        PhotoAsset {
            id: id.to_string(),
            library_id: "folder".to_string(),
            display_name: name.to_string(),
            files: vec![source_file(name, FileKind::Jpeg), source_file("x.RW2", FileKind::Raw)],
            captured: CaptureTime {
                source: TimeSource::JpegCapture,
                year: 2026,
                month: 6,
                day: 18,
                hour: 8,
                minute: 0,
                second: 0,
                nanosecond: 0,
                utc_offset_minutes: None,
            },
            sample: None,
        }
    }

    #[test]
    fn sample_pick_uses_preset_groups_and_skips_real_trash() {
        let mut shell = Shell::new();
        shell.on_control(ControlId::Sample("alpineTrip".to_string()), 0);
        assert!(matches!(shell.dialog, Some(AppDialog::Mode(ModeContext::Candidate { .. }))));
        shell.on_control(ControlId::ChoosePick, 1000);
        assert_eq!(shell.route, AppRoute::Groups);
        assert_eq!(shell.snapshot.as_ref().unwrap().source, GroupingSource::Sample);
        assert_eq!(shell.analysis_calls, 0);
        shell.on_control(ControlId::TrashOpen, 2000);
        assert!(shell.trash.is_none());
        assert_eq!(shell.notice.as_deref(), Some(SAMPLE_MARK_ONLY));
        shell.pump();
        assert_eq!(shell.analysis_calls, 0);
        assert_eq!(shell.route, AppRoute::Groups);
    }

    #[test]
    fn shortcuts_go_through_map_key_before_the_review_book() {
        let mut shell = Shell::new();
        shell.on_control(ControlId::Sample("alpineTrip".to_string()), 0);
        shell.on_control(ControlId::ChoosePick, 1000);
        let day = shell.snapshot.as_ref().unwrap().days[0].day_key.clone();
        shell.on_control(ControlId::SelectDay(day), 2000);
        let group = shell.snapshot.as_ref().unwrap().days[0]
            .normal_group
            .as_ref()
            .unwrap()
            .group_id
            .clone();
        let member = shell.snapshot.as_ref().unwrap().days[0]
            .normal_group
            .as_ref()
            .unwrap()
            .member_ids[0]
            .clone();
        shell.on_control(ControlId::OpenGroup(group), 3000);
        assert_eq!(shell.route, AppRoute::Review);
        press(&mut shell, LogicalKey::Char('a'), Modifiers { ctrl: false, alt: true, shift: false });
        assert_eq!(shell.reviews.photo(&member).disposition, Disposition::Pending);
        press(&mut shell, LogicalKey::Char('a'), Modifiers::NONE);
        assert_eq!(shell.reviews.photo(&member).disposition, Disposition::Deleted);
        assert!(!shell.reviews.photo(&member).liked);
    }

    #[test]
    fn zoom_keeps_the_decoded_slot() {
        let mut shell = Shell::new();
        shell.on_control(ControlId::Sample("tokyoStreet".to_string()), 0);
        shell.on_control(ControlId::ChoosePreview, 1000);
        assert_eq!(shell.route, AppRoute::Preview);
        let decodes = shell.slots[0].decodes;
        assert!(decodes >= 1);
        press(&mut shell, LogicalKey::Char('+'), Modifiers::NONE);
        assert_eq!(shell.canvas.zoom, 1.5);
        assert_eq!(shell.slots[0].decodes, decodes);
        assert!(shell.slots[0].rgba.is_some());
    }

    #[test]
    fn optional_real_folder_reaches_groups() {
        let Ok(dir) = std::env::var("PICKPICK_ANALYZE_DIR") else {
            return;
        };
        if !pickpick_ffi::native_analyze_status().linked {
            return;
        }
        let path = std::path::Path::new(&dir);
        let library = scan_directory(path, &ScanOptions::with_zone(ImportZone::capture()))
            .unwrap_or_else(|error| panic!("scan {dir} exists={} {error:?}", path.exists()));
        let mut shell = Shell::new();
        shell.present_candidate(library.manifest);
        shell.on_control(ControlId::ChoosePick, 1);
        let started = std::time::Instant::now();
        while shell.route == AppRoute::Analysis && started.elapsed().as_secs() < 180 {
            shell.pump();
            if shell.route == AppRoute::Analysis {
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
        }
        assert_eq!(shell.route, AppRoute::Groups, "{:?}", shell.failure);
        assert!(shell.snapshot.is_some());
    }

    #[test]
    fn real_library_analysis_stops_on_the_unlinked_abi() {
        let mut shell = Shell::new();
        let manifest = LibraryManifest {
            library_id: "folder".to_string(),
            name: "出差".to_string(),
            root: None,
            sample_id: None,
            time_zone_id: "+08:00".to_string(),
            photos: vec![plain_photo("a", "a.JPG"), plain_photo("b", "b.JPG")],
            warnings: Vec::new(),
        };
        shell.present_candidate(manifest);
        shell.on_control(ControlId::ChoosePick, 1000);
        assert_eq!(shell.route, AppRoute::Analysis);
        if pickpick_ffi::native_analyze_status().linked {
            return;
        }
        shell.pump();
        assert_eq!(shell.route, AppRoute::Failure);
        assert!(shell.failure.as_ref().unwrap().message.contains("C ABI"));
        assert!(!shell.failure.as_ref().unwrap().input_changed);
        assert!(shell.snapshot.is_none());
    }

    #[test]
    fn paired_jpeg_failure_does_not_show_raw_pixels() {
        let mut shell = Shell::new();
        let manifest = LibraryManifest {
            library_id: "folder".to_string(),
            name: "出差".to_string(),
            root: None,
            sample_id: None,
            time_zone_id: "+08:00".to_string(),
            photos: vec![plain_photo("a", "missing-a.JPG")],
            warnings: Vec::new(),
        };
        shell.present_candidate(manifest);
        shell.on_control(ControlId::ChoosePreview, 1000);
        assert!(shell.slots[0].rgba.is_none());
        assert_eq!(shell.slots[0].key.as_ref().map(|key| key.source), Some(DisplaySource::Jpeg));
        let message = shell.slots[0].failure.clone().unwrap_or_default();
        assert!(message.contains("JPG") || message.contains("JPEG") || message.contains("libjpeg") || message.contains("无法"));
        shell.on_control(ControlId::SetSource(DisplaySource::Raw), 2000);
        shell.sync_slots();
        assert_eq!(shell.slots[0].key.as_ref().map(|key| key.source), Some(DisplaySource::Raw));
        assert!(shell.slots[0].rgba.is_none());
        assert_eq!(shell.slots[0].failure.as_deref(), Some(crate::copy::RAW_DEVELOP_FAILED));
    }

    #[test]
    fn stale_analysis_token_is_rejected() {
        let shell = Shell::new();
        let tokens = shell.tokens();
        assert!(!tokens.accepts_analysis(SessionId(9), "other", SessionId(1)));
    }

    #[test]
    fn drop_rejects_files_and_multiple_items_without_a_dialog() {
        let mut shell = Shell::new();
        shell.accept_drop(&[PathBuf::from("a"), PathBuf::from("b")]);
        assert_eq!(shell.notice.as_deref(), Some(DROP_ONE));
        shell.accept_drop(&[PathBuf::from("photo.jpg")]);
        assert_eq!(shell.notice.as_deref(), Some(DROP_FOLDER));
        assert!(shell.dialog.is_none());
    }
}
