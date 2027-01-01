// version: 1.2
// author: wilbur
// decription: 页面会话状态机、图库分析历史与原件恢复入口

//! 按键先交给 `map_key` 和 `PressCommit`，再调用选片事务。
//! 这里不自己判断 A、D、方向键代表哪一个决定。
//! 示例图库发布预置分组，不调用分析 C ABI，也不调用回收站移动。
//! 已经导入的真实图库在确认清单后才调用 `IFileOperation`。

use std::collections::BTreeSet;
use std::fs;
use std::io::Read;
use std::os::windows::fs::OpenOptionsExt;
use std::path::PathBuf;

use pickpick_core::{
    apply_with_viewer, build_trash_publish, build_trash_restore, publish_if_valid, set_favorites_only,
    toggle_like_with_viewer, undo_with_viewer, AcceptedLibrary, AppDialog, AppRoute, Decision, Disposition, GroupKind,
    GroupingSnapshot, GroupingSource, LibraryManifest, LibraryMode, ModeContext, PhotoAsset, ReviewBook, ReviewGroup,
    SessionId, SessionTokens, TrashPublishInput, TrashPublishPlan, TrashRestoreInput, TrashRestorePlan, ViewerState,
};
use pickpick_ffi::{decode_still_bytes, start_analysis, NativeAnalysis};
use pickpick_platform::{
    scan_directory, scan_directory_with_progress, system_folder_dialog, verify_library, verify_library_with_progress,
    DirectoryIdentity, ImportZone, ScanOptions, ScannedLibrary, TrackedSource,
};
use pickpick_rules::{
    library_content_width, similar_collage_height, similar_grid_columns, map_blank_click, map_key, DialogKind, InputAction, InputContext, LogicalKey, Modifiers, PressCommit, PressContext,
    ReviewKeyDecision, Route, TemplateSide,
};

use crate::canvas::{
    downsample, load_requested, load_requested_scaled, source_file, CanvasView, DisplayRole, DisplaySource, OriginalRequestKey, RgbaImage, TextureSlot, ZOOM_STEP,
};
use crate::copy::{DROP_EMPTY, DROP_FOLDER, DROP_ONE, DROP_UNREADABLE, RAW_DEVELOP_FAILED, SAMPLE_MARK_ONLY};
use crate::samples::{self, accepted, preset_snapshot, request_for};
use crate::theme::{Metrics, INITIAL_WIDTH, INITIAL_HEIGHT};
#[path = "thumbnail.rs"]
pub(crate) mod thumbnail;
use thumbnail::{Thumbnail, ThumbnailCache, ThumbnailKey, THUMBNAIL_LONG_EDGE};
#[path = "history.rs"]
mod history;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ControlId {
    OpenFolder,
    Recovery,
    Records,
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
    RetryImage(usize),
    Rotate,
    RotateLeft,
    SetSource(DisplaySource),
    ToggleLike,
    ToggleFavorites,
    MovePhoto(i32),
    SelectPhoto(String),
    RetryThumbnail(ThumbnailKey),
    Template(TemplateSide),
    TrashToggle(String),
    TrashToggleGroup(String),
    TrashToggleAll,
    TrashClear(String),
    TrashClearSelected,
    TrashConfirmRequest,
    TrashExecute(SessionId),
    TrashBackToManifest,
    TrashShowFull(String),
    TrashReview(String),
    TrashScroll(i32),
    TrashOpenProtect,
    TrashRetry { token: String, relative: String },
    ReconcileLibrary,
    TrashRestore,
    TrashDismiss,
    ShowAllPhotos,
    HistoryOpen,
    HistoryEntry(String),
    Reanalyze,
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
pub struct OriginalReview {
    pub photo_id: String,
    pub failure: String,
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashRow {
    pub photo_id: String,
    pub display_name: String,
    pub group_title: String,
    pub file_count: usize,
    pub relative_names: Vec<String>,
    pub other_side: String,
    pub conflict: bool,
    pub residual: bool,
    pub image_blocked: bool,
}

impl TrashRow {
    pub(crate) fn selectable(&self) -> bool {
        !self.conflict && !self.residual && !self.image_blocked
    }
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
    pub list_offset: usize,
    pub frozen_names: Vec<String>,
    pub frozen_photos: usize,
    pub frozen_files: usize,
    pub album_name: String,
    pub space_note: String,
    pub protect_dir: String,
    pub operation_token: String,
}

impl TrashUi {
    pub(crate) fn selection_state(&self, group: Option<&str>) -> (usize, usize) {
        let mut available = 0;
        let mut selected = 0;
        for row in &self.rows {
            if !row.selectable() || group.is_some_and(|title| title != row.group_title) { continue; }
            available += 1;
            selected += usize::from(self.selected.contains(&row.photo_id));
        }
        (selected, available)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecordedTrashItem {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub recycle_path: Option<String>,
    pub staged_path: String,
    pub byte_size: u64,
    pub restored: bool,
}

#[derive(Clone, Debug)]
struct ImportedFolder {
    folder: PathBuf,
    root: DirectoryIdentity,
    sources: Vec<TrackedSource>,
    zone: ImportZone,
}

#[derive(Clone, Debug)]
struct PreDeleteState {
    operation_id: SessionId,
    imported: ImportedFolder,
    residual_ids: BTreeSet<String>,
    moved: BTreeSet<String>,
    restored: BTreeSet<String>,
    note: Option<String>,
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

#[derive(Clone, Debug)]
struct ConfirmCredential {
    library_id: String,
    revision: SessionId,
    root: DirectoryIdentity,
    day_key: String,
    manifest_id: SessionId,
    operation_id: SessionId,
    token: String,
    photo_ids: Vec<String>,
    targets: Vec<pickpick_platform::ProtectTarget>,
}

struct ArmedPointer {
    control: ControlId,
    context: PressContext,
}

/// 键盘导航按完整行定位，绘制时允许末行超出窗口。
#[derive(Clone, Copy)]
pub struct GroupViewport {
    pub columns: usize,
    pub date_rows: usize,
    pub date_row_height: f64,
    pub card_top: f64,
    pub dates: f64,
    pub details: f64,
    pub heading: f64,
    pub spacing: f64,
    pub available: f64,
    normal_height: f64,
    similar_height: f64,
    gap: f64,
}

impl GroupViewport {
    pub fn new(metrics: Metrics) -> Self {
        let short = metrics.short();
        let date_row_height = pickpick_rules::library_cover_side(metrics.narrow()) + if metrics.narrow() { 24.0 } else { 28.0 };
        let dates = metrics.header_height() + if short { 46.0 } else { 66.0 };
        let details = metrics.height - if short { 190.0 } else { 226.0 };
        let card_top = metrics.header_height() + if short { 88.0 } else { 110.0 };
        Self {
            columns: similar_grid_columns(library_content_width(metrics.width), metrics.narrow()),
            date_rows: (((details - dates - 12.0) / date_row_height).floor() as usize).max(1),
            dates, details,
            heading: if short { 30.0 } else { 36.0 },
            spacing: if short { 20.0 } else { 30.0 },
            date_row_height,
            card_top,
            available: metrics.height - card_top - 14.0,
            normal_height: pickpick_rules::normal_card_height(metrics.height) + 34.0,
            similar_height: similar_collage_height(metrics.height) + if short { 63.0 } else { 69.0 },
            gap: pickpick_rules::similar_grid_gap(metrics.narrow()),
        }
    }

    pub fn row_for(self, group: usize, normal: bool) -> usize {
        if normal && group == 0 { 0 } else {
            usize::from(normal) + (group - usize::from(normal)) / self.columns
        }
    }

    pub fn rows(self, count: usize, normal: bool) -> usize {
        if count == 0 { 0 } else { self.row_for(count - 1, normal) + 1 }
    }

    pub fn row_height(self, row: usize, normal: bool) -> f64 {
        if normal && row == 0 { self.normal_height } else { self.similar_height }
    }

    pub fn prefix(self, row: usize, normal: bool) -> f64 {
        if !normal && row == 0 { return self.heading * 2.0 + 60.0 + self.spacing; }
        if row <= usize::from(normal) { self.heading } else { 0.0 }
    }

    pub fn row_span(self, row: usize, normal: bool) -> f64 {
        let gap = if normal && row == 0 { self.spacing } else { self.gap };
        self.row_height(row, normal) + gap + self.prefix(row, normal)
    }

    pub fn visible_rows(self, offset: usize, total: usize, normal: bool) -> usize {
        let mut height = 0.0;
        let mut visible = 0;
        for row in offset..total {
            height += self.row_span(row, normal);
            if height > self.available + self.gap && visible > 0 { break; }
            visible += 1;
        }
        visible
    }

    pub fn last_offset(self, total: usize, normal: bool) -> usize {
        let mut offset = total.saturating_sub(1);
        while offset > 0 && self.visible_rows(offset - 1, total, normal) == total - offset + 1 { offset -= 1; }
        offset
    }

    pub fn row_y(self, row: usize, offset: usize, normal: bool) -> f64 {
        self.card_top + (offset..row).map(|item| self.row_span(item, normal)).sum::<f64>()
    }
}

fn reveal_row(offset: usize, row: usize, visible: usize, total: usize) -> usize {
    offset.min(row).max((row + 1).saturating_sub(visible)).min(total.saturating_sub(visible))
}

pub(crate) struct ImportProgress {
    pub folder: String,
    pub stage: &'static str,
    pub done: usize,
    pub total: Option<usize>,
    pub started: std::time::Instant,
    published: std::time::Instant,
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
    pub date_offset: usize,
    pub group_offset: usize,
    pub group_focus: Option<usize>,
    group_metrics: Metrics,
    pub viewer: ViewerState,
    pub canvas: CanvasView,
    pub source: DisplaySource,
    pub slots: [TextureSlot; 2],
    thumbnails: ThumbnailCache,
    pub failure: Option<FailureState>,
    pub trash: Option<TrashUi>,
    pub recovery: pickpick_platform::Recovery,
    pub protect_dir_available: bool,
    pub full_text: Option<String>,
    pub full_offset: usize,
    sheet_generation: u64,
    pub mode_offset: usize,
    pub(crate) import_progress: Option<ImportProgress>,
    analysis_started: Option<std::time::Instant>,
    pub review: Option<OriginalReview>,
    pub keep_both_left: Option<String>,
    pub keep_both_right: Option<String>,
    pub auto_kept_name: Option<String>,
    pub show_auto_kept: bool,
    pub busy: bool,
    pub restore_pick: bool,
    pub analysis_calls: u32,
    pub analysis_days: u64,
    pub batches: u64,
    pub skipped: u64,
    pub analysis_photos: u64,
    pub analysis_pairs: u64,
    pub analysis_compared: u64,
    press: PressCommit,
    held_key: Option<LogicalKey>,
    group_enter: Option<PressContext>,
    effect: ShellEffect,
    id_clock: u128,
    last_control: Option<(ControlId, u128)>,
    rotations: Vec<(String, i32)>,
    group_rotations: Vec<(String, i32)>,
    imported: Option<ImportedFolder>,
    pending_import: Option<ImportedFolder>,
    pre_delete: Option<PreDeleteState>,
    analysis: Option<NativeAnalysis>,
    confirm: Option<ConfirmCredential>,
    library_stale: Option<String>,
    image_blocked: BTreeSet<String>,
    residual_ids: BTreeSet<String>,
    armed: Option<ArmedPointer>,
    pub(crate) work_cancel: Option<std::sync::Arc<std::sync::atomic::AtomicBool>>,
    pub(crate) history: history::HistoryState,
    pub(crate) before_operation: Option<Box<dyn Fn(&Shell) -> bool>>,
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
            date_offset: 0,
            group_offset: 0,
            group_focus: None,
            group_metrics: Metrics::new(INITIAL_WIDTH, INITIAL_HEIGHT),
            viewer: ViewerState::default(),
            canvas: CanvasView::default(),
            source: DisplaySource::Jpeg,
            slots: [TextureSlot::default(), TextureSlot::default()],
            thumbnails: ThumbnailCache::default(),
            failure: None,
            trash: None,
            recovery: pickpick_platform::Recovery::default(),
            protect_dir_available: false,
            full_text: None,
            full_offset: 0,
            sheet_generation: 0,
            mode_offset: 0,
            import_progress: None,
            analysis_started: None,
            review: None,
            keep_both_left: None,
            keep_both_right: None,
            auto_kept_name: None,
            show_auto_kept: false,
            busy: false,
            restore_pick: false,
            analysis_calls: 0,
            analysis_days: 0,
            batches: 0,
            skipped: 0,
            analysis_photos: 0,
            analysis_pairs: 0,
            analysis_compared: 0,
            press: PressCommit::default(),
            held_key: None,
            group_enter: None,
            effect: ShellEffect::None,
            id_clock: 0,
            last_control: None,
            rotations: Vec::new(),
            group_rotations: Vec::new(),
            imported: None,
            pending_import: None,
            pre_delete: None,
            analysis: None,
            confirm: None,
            library_stale: None,
            image_blocked: BTreeSet::new(),
            residual_ids: BTreeSet::new(),
            armed: None,
            work_cancel: None,
            before_operation: None,
            history: history::HistoryState::default(),
        }
    }

    pub fn load_recovery(&mut self) {
        if self.route != AppRoute::Home || self.dialog.is_some() || self.busy { return; }
        self.notice = None;
        self.recovery = pickpick_platform::recovery();
        self.dialog = Some(AppDialog::Recovery);
    }

    pub fn arm_pointer(&mut self, control: ControlId) {
        self.cancel_pointer();
        self.armed = Some(ArmedPointer {
            control,
            context: self.press_context(),
        });
    }

    pub fn cancel_pointer(&mut self) {
        self.armed = None;
        self.held_key = None;
        self.group_enter = None;
        self.press.cancel();
    }

    pub fn release_pointer(&mut self, control: Option<ControlId>) -> bool {
        let Some(armed) = self.armed.take() else {
            return false;
        };
        let Some(control) = control else {
            return false;
        };
        if armed.control != control || armed.context != self.press_context() {
            return false;
        }
        self.activate(control);
        true
    }

    pub fn scroll_trash(&mut self, delta: i32) {
        let limit = crate::present::present(self, self.group_metrics.width, self.group_metrics.height).scroll_limit;
        let offset = if self.full_text.is_some() || self.review.is_some() {
            &mut self.full_offset
        } else if matches!(self.dialog, Some(AppDialog::Mode(_))) {
            &mut self.mode_offset
        } else if matches!(self.dialog, Some(AppDialog::History)) {
            &mut self.history.offset
        } else if matches!(self.dialog, Some(AppDialog::Shortcuts | AppDialog::Recovery)) {
            return;
        } else if let Some(trash) = &mut self.trash {
            &mut trash.list_offset
        } else { return; };
        *offset = (*offset).min(limit).saturating_add_signed(delta as isize).min(limit);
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

    fn cancel_requested(&self) -> bool {
        self.work_cancel.as_ref().is_some_and(|flag| flag.load(std::sync::atomic::Ordering::Acquire))
    }

    pub fn close_window(&mut self) {
        self.writeProgressHistory();
        self.stop_analysis();
        self.dialog = None;
        self.candidate = None;
        self.failure = None;
        self.trash = None;
        self.confirm = None;
        self.armed = None;
        self.busy = false;
        self.keep_both_left = None;
        self.keep_both_right = None;
        self.request_id = None;
    }

    pub fn on_key(&mut self, key: LogicalKey, modifiers: Modifiers, repeat: bool, pressed: bool) {
        if pressed && !repeat {
            self.cancel_pointer();
            self.held_key = Some(key);
        } else if self.held_key != Some(key) {
            return;
        } else if !pressed {
            self.held_key = None;
        }
        if self.route == AppRoute::Groups && self.dialog.is_none() && !self.sheet_open() && !modifiers.ctrl && !modifiers.alt {
            if key == LogicalKey::Enter {
                if pressed && !repeat {
                    self.group_enter = Some(self.press_context());
                } else if !pressed && self.group_enter.take().as_ref() != Some(&self.press_context()) {
                    return;
                }
            }
            if self.navigate_groups(key, pressed, repeat) {
                self.press.cancel();
                return;
            }
        }
        let context = self.input_context();
        let recorded = self.press_context();
        if pressed {
            if repeat {
                if let Some(action) = self.press.key_repeat(&recorded) {
                    self.apply_input(action);
                    self.press.key_down(self.press_context(), action);
                }
                return;
            }
            let Some(action) = map_key(&context, key, modifiers, false) else {
                self.press.begin(recorded);
                return;
            };
            if let Some(commit) = self.press.key_down(recorded, action) {
                self.apply_input(commit);
                self.press.key_down(self.press_context(), action);
            }
        } else if let Some(action) = self.press.key_up(&recorded) {
            self.apply_input(action);
        }
    }

    pub fn set_group_viewport(&mut self, width: f64, height: f64) {
        let metrics = Metrics::new(width, height);
        if metrics == self.group_metrics { return; }
        self.group_metrics = metrics;
        self.reveal_group_focus();
    }

    pub fn scroll_film(&mut self, delta: i32) {
        if self.route == AppRoute::Preview && self.dialog.is_none() && !self.sheet_open() {
            self.cancel_pointer();
            self.move_photo(delta);
        }
    }

    pub fn scroll_groups(&mut self, dates: bool, delta: i32) {
        if self.route != AppRoute::Groups || self.dialog.is_some() || self.sheet_open() { return; }
        let view = GroupViewport::new(self.group_metrics);
        let Some(snapshot) = &self.snapshot else { return; };
        if dates {
            self.date_offset = self.date_offset.saturating_add_signed(delta as isize)
                .min(snapshot.days.len().saturating_sub(view.date_rows));
        } else if let Some(day) = snapshot.days.iter().find(|day| Some(&day.day_key) == self.selected_day.as_ref()) {
            self.group_offset = self.group_offset.saturating_add_signed(delta as isize)
                .min(view.last_offset(view.rows(day.groups().len(), day.normal_group.is_some()), day.normal_group.is_some()));
        }
        self.cancel_pointer();
    }

    fn select_day(&mut self, day: String) {
        if self.snapshot.as_ref().is_some_and(|snapshot| snapshot.days.iter().any(|entry| entry.day_key == day)) {
            if self.selected_day.as_ref() != Some(&day) {
                self.group_offset = 0;
                self.selected_group = None;
            }
            self.selected_day = Some(day);
            self.group_focus = None;
            self.reveal_group_focus();
            self.markProgressDirty();
        }
    }

    fn reveal_group_focus(&mut self) {
        let view = GroupViewport::new(self.group_metrics);
        let Some(snapshot) = &self.snapshot else { return; };
        if let Some(index) = snapshot.days.iter().position(|day| Some(&day.day_key) == self.selected_day.as_ref()) {
            self.date_offset = reveal_row(self.date_offset, index, view.date_rows, snapshot.days.len());
            let day = &snapshot.days[index];
            let count = day.groups().len();
            if let Some(focus) = self.group_focus.filter(|_| count > 0) {
                let focus = focus.min(count - 1);
                self.group_focus = Some(focus);
                let normal = day.normal_group.is_some();
                let total = view.rows(count, normal);
                let row = view.row_for(focus, normal);
                self.group_offset = self.group_offset.min(row).min(view.last_offset(total, normal));
                while row >= self.group_offset + view.visible_rows(self.group_offset, total, normal) { self.group_offset += 1; }
            } else {
                self.group_focus = None;
                self.group_offset = self.group_offset.min(view.last_offset(view.rows(count, day.normal_group.is_some()), day.normal_group.is_some()));
            }
        }
    }

    fn navigate_groups(&mut self, key: LogicalKey, pressed: bool, repeat: bool) -> bool {
        if !matches!(key, LogicalKey::Tab | LogicalKey::Up | LogicalKey::Down | LogicalKey::Left | LogicalKey::Right | LogicalKey::Enter) { return false; }
        let Some(snapshot) = &self.snapshot else { return true; };
        let Some(day_index) = snapshot.days.iter().position(|day| Some(&day.day_key) == self.selected_day.as_ref()) else { return true; };
        let day = &snapshot.days[day_index];
        let groups = day.groups();
        if key == LogicalKey::Enter {
            if !pressed {
                if let Some(group) = self.group_focus.and_then(|index| groups.get(index)) {
                    let id = group.group_id.clone();
                    self.open_group(&id);
                } else if !groups.is_empty() {
                    self.group_focus = Some(0);
                    self.reveal_group_focus();
                }
            }
            return true;
        }
        if !pressed { return true; }
        if key == LogicalKey::Tab && !repeat {
            self.group_focus = if self.group_focus.is_some() || groups.is_empty() { None } else { Some(0) };
        } else if let Some(focus) = self.group_focus {
            let columns = GroupViewport::new(self.group_metrics).columns;
            let delta = match key {
                LogicalKey::Left => -1,
                LogicalKey::Right => 1,
                LogicalKey::Up => -(columns as isize),
                LogicalKey::Down => columns as isize,
                _ => 0,
            };
            self.group_focus = Some(focus.saturating_add_signed(delta).min(groups.len().saturating_sub(1)));
        } else if matches!(key, LogicalKey::Up | LogicalKey::Down) {
            let index = day_index.saturating_add_signed(if key == LogicalKey::Up { -1 } else { 1 }).min(snapshot.days.len() - 1);
            self.select_day(snapshot.days[index].day_key.clone());
        } else if key == LogicalKey::Right && !groups.is_empty() {
            self.group_focus = Some(0);
        }
        self.reveal_group_focus();
        true
    }

    pub fn on_blank(&mut self) {
        if let Some(action) = map_blank_click(&self.input_context()) {
            self.apply_input(action);
        }
    }

    pub fn on_canvas_double_click(&mut self, photo_id: &str) {
        if self.dialog.is_some() || self.sheet_open() {
            return;
        }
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
        if self.dialog.is_some() || self.sheet_open() || self.busy {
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
        self.import_path(&paths[0], false);
    }

    pub fn complete_folder_pick(&mut self) {
        if self.dialog.is_some() || self.sheet_open() || self.busy {
            return;
        }
        match system_folder_dialog() {
            Ok(Some(path)) if !self.cancel_requested() => self.import_path(&path, false),
            Ok(Some(_)) => {}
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
            if let Err(message) = self.confirm_imported(&manifest) {
                self.fail_analysis(message);
                return;
            }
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
            self.batches = progress.batches;
            self.skipped = progress.skipped;
            self.analysis_pairs = progress.candidates;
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
        if self.route == AppRoute::Review && self.is_comparing() {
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

    fn begin_import_work(&mut self, folder: String, stage: &'static str, total: Option<usize>) {
        let now = std::time::Instant::now();
        self.busy = true;
        self.notice = None;
        self.import_progress = Some(ImportProgress { folder, stage, done: 0, total, started: now, published: now });
        self.publish_import();
    }

    fn publish_import(&self) {
        if self.before_operation.as_ref().is_some_and(|publish| !publish(self)) {
            if let Some(cancel) = &self.work_cancel {
                cancel.store(true, std::sync::atomic::Ordering::Release);
            }
        }
    }

    fn report_import(&mut self, stage: &'static str, done: usize, total: Option<usize>) {
        let Some(progress) = &mut self.import_progress else { return; };
        if progress.stage == stage && Some(done) != total && progress.published.elapsed().as_millis() < 40 {
            return;
        }
        progress.stage = stage;
        progress.done = done;
        progress.total = total;
        progress.published = std::time::Instant::now();
        self.publish_import();
    }

    fn end_import_work(&mut self) {
        self.busy = false;
        self.import_progress = None;
    }

    #[allow(non_snake_case)]
    fn import_path(&mut self, path: &std::path::Path, fromHistory: bool) {
        let folder = path.file_name().unwrap_or(path.as_os_str()).to_string_lossy().into_owned();
        self.begin_import_work(folder.clone(), "正在读取文件夹", None);
        let mut options = ScanOptions::with_zone(ImportZone::capture());
        options.cancel = self.work_cancel.clone();
        let scanned = scan_directory_with_progress(path, &options, |done, total| {
            let stage = if total.is_some() { "正在读取照片信息" } else { "正在读取文件夹" };
            self.report_import(stage, done, total);
        });
        if self.cancel_requested() {
            self.end_import_work();
            self.notice = Some("已取消导入".to_string());
            return;
        }
        match scanned {
            Ok(library) if library.manifest.photos.is_empty() => {
                self.notice = Some(DROP_EMPTY.to_string());
            }
            Ok(library) => {
                self.pending_import = Some(ImportedFolder {
                    folder: path.to_path_buf(),
                    root: library.root.clone(),
                    sources: library.sources,
                    zone: options.zone,
                });
                let mut manifest = library.manifest;
                note_undecodable_stills(&mut manifest, |done, total| {
                    self.report_import("正在检查图片格式", done, Some(total));
                    !self.cancel_requested()
                });
                if self.cancel_requested() {
                    self.pending_import = None;
                    self.notice = Some("已取消导入".to_string());
                } else {
                    self.present_candidate(manifest);
                }
            }
            Err(error) => {
                self.notice = Some(if fromHistory {
                    crate::copy::historyUnavailable(&folder)
                } else if error.code == 2 {
                    error.message
                } else {
                    DROP_UNREADABLE.to_string()
                });
            }
        }
        self.end_import_work();
    }

    fn present_candidate(&mut self, manifest: LibraryManifest) {
        let import_id = self.next_id();
        self.import_id = Some(import_id);
        self.dialog_id = Some(import_id);
        self.mode_offset = 0;
        self.candidate = Some(manifest);
        self.dialog = Some(AppDialog::Mode(ModeContext::Candidate { import_id }));
        self.route = AppRoute::Home;
        self.notice = None;
    }

    fn next_id(&mut self) -> SessionId {
        self.id_clock += 1;
        SessionId(self.id_clock)
    }

    fn control_reaches(&self, id: &ControlId) -> bool {
        if self.sheet_open() {
            return matches!(id, ControlId::CancelDialog | ControlId::TrashScroll(_));
        }
        if self.library_stale.is_some() && self.dialog.is_none() && !matches!(id, ControlId::Reimport | ControlId::OpenFolder | ControlId::ReconcileLibrary | ControlId::Help | ControlId::Sample(_) | ControlId::TrashShowFull(_) | ControlId::HistoryOpen | ControlId::HistoryEntry(_)) {
            return false;
        }
        match &self.dialog {
            None => true,
            Some(AppDialog::Shortcuts) => matches!(id, ControlId::CancelDialog),
            Some(AppDialog::Template { .. }) => matches!(id, ControlId::CancelDialog | ControlId::Template(_) | ControlId::RetryThumbnail(_)),
            Some(AppDialog::Mode(_)) => matches!(id, ControlId::CancelDialog | ControlId::ChoosePreview | ControlId::ChoosePick | ControlId::TrashScroll(_)),
            Some(AppDialog::TrashManifest { .. }) => matches!(
                id,
                ControlId::CancelDialog
                    | ControlId::TrashScroll(_)
                    | ControlId::TrashToggle(_)
                    | ControlId::TrashToggleGroup(_)
                    | ControlId::TrashToggleAll
                    | ControlId::RetryThumbnail(_)
                    | ControlId::TrashClear(_)
                    | ControlId::TrashClearSelected
                    | ControlId::TrashConfirmRequest
                    | ControlId::TrashShowFull(_)
                    | ControlId::TrashReview(_)
            ),
            Some(AppDialog::TrashConfirm { .. }) => {
                matches!(id, ControlId::TrashBackToManifest | ControlId::TrashScroll(_) | ControlId::TrashExecute(_))
            }
            Some(AppDialog::TrashExecuting { .. }) => false,
            Some(AppDialog::TrashResult { .. }) => matches!(
                id,
                ControlId::TrashRestore | ControlId::TrashOpenProtect | ControlId::TrashScroll(_) | ControlId::TrashDismiss | ControlId::ReconcileLibrary
            ),
            Some(AppDialog::Recovery) => matches!(id, ControlId::CancelDialog | ControlId::Records | ControlId::TrashShowFull(_) | ControlId::TrashRetry { .. }),
            Some(AppDialog::History) => matches!(id, ControlId::CancelDialog | ControlId::HistoryEntry(_) | ControlId::TrashScroll(_) | ControlId::TrashShowFull(_)),
        }
    }

    fn activate(&mut self, id: ControlId) {
        if !self.control_reaches(&id) {
            return;
        }
        match id {
            ControlId::OpenFolder => self.effect = ShellEffect::PickFolder,
            ControlId::Recovery => self.load_recovery(),
            ControlId::HistoryOpen => self.openHistory(),
            ControlId::HistoryEntry(id) => self.importHistoryEntry(&id),
            ControlId::Reanalyze => self.reanalyze(),
            ControlId::Records => {
                if self.dialog != Some(AppDialog::Recovery) { return; }
                let records = pickpick_platform::reconcile_lines();
                if records.is_empty() {
                    self.recovery = pickpick_platform::recovery();
                    self.notice = Some("未读取到本机恢复记录。".into());
                } else {
                    self.activate(ControlId::TrashShowFull(records.join("\n")));
                }
            }
            ControlId::Help => self.apply_input(InputAction::Help),
            ControlId::ResumeLibrary => self.resume_library(),
            ControlId::Sample(sample_id) => self.open_sample(&sample_id),
            ControlId::ChoosePreview => self.choose(LibraryMode::Preview),
            ControlId::ChoosePick => self.choose(LibraryMode::Pick),
            ControlId::CancelDialog => {
                if self.sheet_open() {
                    self.close_top_sheet();
                    return;
                }
                self.apply_input(InputAction::DismissDialog);
            }
            ControlId::CancelAnalysis => self.apply_input(InputAction::Cancel),
            ControlId::RetryAnalysis => self.retry(),
            ControlId::Reimport => self.effect = ShellEffect::PickFolder,
            ControlId::Back => self.apply_input(InputAction::Back),
            ControlId::SwitchPreview => self.switch_mode(LibraryMode::Preview),
            ControlId::SwitchPick => self.switch_mode(LibraryMode::Pick),
            ControlId::SelectDay(day) => self.select_day(day),
            ControlId::OpenGroup(group_id) => self.open_group(&group_id),
            ControlId::TrashOpen => self.open_trash(),
            ControlId::Decide(decision) => self.apply_input(InputAction::Decide(decision)),
            ControlId::Undo => self.apply_input(InputAction::Undo),
            ControlId::ZoomIn => self.apply_input(InputAction::ZoomIn),
            ControlId::ZoomOut => self.apply_input(InputAction::ZoomOut),
            ControlId::Fit => self.apply_input(InputAction::Fit),
            ControlId::RetryImage(index) => {
                if let Some(slot) = self.slots.get_mut(index) {
                    if slot.failure.is_some() { slot.invalidate(); self.sync_slots(); }
                }
            }
            ControlId::Rotate => self.rotate(90),
            ControlId::RotateLeft => self.rotate(-90),
            ControlId::SetSource(source) => self.set_source(source),
            ControlId::ToggleLike => self.apply_input(InputAction::ToggleLike),
            ControlId::ToggleFavorites => self.toggle_favorites(),
            ControlId::MovePhoto(delta) => self.apply_input(InputAction::MovePhoto { delta }),
            ControlId::SelectPhoto(id) => {
                if self.route == AppRoute::Preview {
                    if let Some(index) = self.shown_preview_ids().iter().position(|photo| photo == &id) {
                        self.viewer.photo_id = Some(id);
                        self.viewer.index = Some(index);
                        self.canvas.fit();
                        self.sync_slots();
                        self.markProgressDirty();
                    }
                }
            }
            ControlId::RetryThumbnail(key) => {
                if self.thumbnail_key(&key.photo_id).as_ref() == Some(&key) {
                    if let Some(Err(reason)) = self.thumbnails.get(&key) {
                        self.notice = Some(format!("缩略图重试：{reason}"));
                    }
                    self.thumbnails.remove(&key);
                }
            }
            ControlId::Template(side) => self.apply_input(InputAction::ChooseTemplate(side)),
            ControlId::TrashToggle(photo_id) => self.toggle_trash(&photo_id),
            ControlId::TrashToggleGroup(title) => self.toggle_trash_selection(Some(&title)),
            ControlId::TrashToggleAll => self.toggle_trash_selection(None),
            ControlId::TrashClear(photo_id) => {
                self.reviews.clear_delete_mark(&photo_id);
                self.rebuild_trash();
                self.markProgressDirty();
            }
            ControlId::TrashClearSelected => {
                let ids: Vec<String> = self
                    .trash
                    .as_ref()
                    .map(|trash| trash.selected.iter().cloned().collect())
                    .unwrap_or_default();
                self.reviews.clear_selected_delete_marks(&ids);
                self.rebuild_trash();
                self.markProgressDirty();
            }
            ControlId::TrashConfirmRequest => self.trash_confirm(),
            ControlId::TrashExecute(operation_id) => self.trash_execute(operation_id),
            ControlId::TrashBackToManifest => self.apply_input(InputAction::TrashBackToManifest),
            ControlId::TrashShowFull(text) => {
                self.sheet_generation = self.sheet_generation.wrapping_add(1);
                self.review = None;
                self.full_text = Some(text);
                self.full_offset = 0;
            }
            ControlId::TrashReview(photo_id) => self.review_original(&photo_id),
            ControlId::TrashScroll(delta) => self.scroll_trash(delta),
            ControlId::TrashOpenProtect => self.open_protect_dir(),
            ControlId::TrashRetry { token, relative } => self.retry_protect(token, relative),
            ControlId::ReconcileLibrary => {
                if self.can_reconcile() { self.reconcile_disk(); }
            }
            ControlId::TrashRestore => self.trash_restore(),
            ControlId::TrashDismiss => self.apply_input(InputAction::TrashDismissResult),
            ControlId::ShowAllPhotos => {
                set_favorites_only(false, &self.preview_order(), &mut self.viewer, &self.reviews);
                self.sync_slots();
                self.markProgressDirty();
            }
        }
    }

    fn apply_input(&mut self, action: InputAction) {
        if self.sheet_open() {
            if action == InputAction::DismissDialog { self.close_top_sheet(); }
            return;
        }
        if self.library_stale.is_some() && self.dialog.is_none() && !matches!(action, InputAction::OpenFolder | InputAction::Help) { return; }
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
            InputAction::DismissDialog => {
                if self.sheet_open() {
                    self.close_top_sheet();
                } else {
                    self.dismiss_dialog();
                }
            }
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
                if self.sheet_open() {
                    self.close_top_sheet();
                } else {
                    self.return_to_manifest();
                }
            }
            InputAction::TrashDismissResult => {
                self.close_top_sheet();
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
        let Some(manifest) = self.candidate.clone() else {
            return false;
        };
        if !manifest.is_sample() {
            if let Some(pending) = self.pending_import.clone() {
                let library = ScannedLibrary {
                    manifest: manifest.clone(),
                    root: pending.root,
                    sources: pending.sources,
                };
                let total = Some(library.sources.len());
                self.begin_import_work(manifest.name.clone(), "正在复核图库文件", total);
                let verified = verify_library_with_progress(&library, |done| {
                    self.report_import("正在复核图库文件", done, total);
                    !self.cancel_requested()
                });
                self.end_import_work();
                if self.cancel_requested() {
                    self.candidate = None;
                    self.pending_import = None;
                    self.dialog = None;
                    self.notice = Some("已取消复核".to_string());
                    return false;
                }
                if let Err(error) = verified {
                    self.candidate = None;
                    self.pending_import = None;
                    self.dialog = None;
                    self.fail_analysis(error.message);
                    return false;
                }
            }
        }
        let Some(manifest) = self.candidate.take() else {
            return false;
        };
        self.writeProgressHistory();
        self.revision = self.next_id();
        self.request_id = None;
        self.reviews = ReviewBook::default();
        self.snapshot = None;
        self.selected_day = None;
        self.selected_group = None;
        self.date_offset = 0;
        self.group_offset = 0;
        self.group_focus = None;
        self.viewer = ViewerState::default();
        self.canvas = CanvasView::default();
        self.source = DisplaySource::Jpeg;
        self.slots = [TextureSlot::default(), TextureSlot::default()];
        self.thumbnails = ThumbnailCache::default();
        self.failure = None;
        self.trash = None;
        self.protect_dir_available = false;
        self.rotations.clear();
        self.group_rotations.clear();
        self.auto_kept_name = None;
        self.show_auto_kept = false;
        self.dialog = None;
        self.pre_delete = None;
        self.confirm = None;
        self.library_stale = None;
        self.image_blocked.clear();
        self.residual_ids.clear();
        self.imported = self.pending_import.take();
        self.manifest = Some(manifest);
        if self.is_sample() {
            self.imported = None;
        }
        self.restoreProgressHistory();
        true
    }

    fn enter_preview(&mut self) {
        self.route = AppRoute::Preview;
        self.restore_pick = false;
        self.dialog = None;
        let order = self.preview_order();
        // 定位只看筛选结果。空收藏保持无目标，不能回填未收藏的第一张。
        pickpick_core::sync_viewer(&order, &mut self.viewer, &self.reviews);
        self.canvas.fit();
        self.sync_slots();
    }

    fn enter_pick(&mut self) {
        self.restore_pick = true;
        if self.is_sample() {
            self.publish_sample();
            return;
        }
        self.slots.iter_mut().for_each(TextureSlot::invalidate);
        match self.restoreFromHistory() {
            Ok(true) => {}
            Ok(false) => self.startNewAnalysis(),
            Err(message) => self.fail_analysis(message),
        }
    }

    #[allow(non_snake_case)]
    fn startNewAnalysis(&mut self) {
        self.stop_analysis();
        self.analysis_started = Some(std::time::Instant::now());
        self.analysis_days = 0;
        self.batches = 0;
        self.skipped = 0;
        self.analysis_photos = 0;
        self.analysis_pairs = 0;
        self.analysis_compared = 0;
        self.request_id = Some(self.next_id());
        self.route = AppRoute::Analysis;
        self.failure = None;
        self.dialog = None;
    }

    pub fn analysis_elapsed(&self) -> u64 { self.analysis_started.map_or(0, |started| started.elapsed().as_secs()) }

    fn stop_analysis(&mut self) {
        self.analysis_started = None;
        if let Some(job) = self.analysis.take() {
            job.cancel();
        }
    }

    fn fail_analysis(&mut self, message: String) {
        let input_changed = message.starts_with("输入已变化");
        self.stop_analysis();
        if input_changed {
            self.snapshot = None;
            self.slots = [TextureSlot::default(), TextureSlot::default()];
        } else if let Some(snapshot) = &self.snapshot {
            self.request_id = Some(snapshot.request_id);
        }
        self.route = AppRoute::Failure;
        self.failure = Some(FailureState { message, input_changed });
    }

    fn confirm_imported(&self, manifest: &LibraryManifest) -> Result<(), String> {
        if manifest.is_sample() {
            return Ok(());
        }
        let Some(imported) = &self.imported else {
            return Ok(());
        };
        verify_library(&ScannedLibrary {
            manifest: manifest.clone(),
            root: imported.root.clone(),
            sources: imported.sources.clone(),
        })
        .map(|_| ())
        .map_err(|error| error.message)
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
        if let Err(message) = self.confirm_imported(&manifest) {
            self.fail_analysis(message);
            return;
        }
        let snapshot = match job.snapshot(&manifest, request_id, self.revision) {
            Ok(snapshot) => snapshot,
            Err(message) => {
                self.fail_analysis(message);
                return;
            }
        };
        if snapshot_all_failed(&snapshot) {
            self.fail_analysis(all_failed_message(&snapshot, &manifest));
            return;
        }
        let request = request_for(&manifest, request_id, self.revision);
        let library = accepted(&manifest, self.revision);
        if let Err(message) = pickpick_core::validate_snapshot(&snapshot, &request, &library, GroupingSource::Similarity) {
            self.fail_analysis(message);
            return;
        }
        self.publishAnalysis(snapshot);
        self.saveSnapshotHistory();
    }

    #[allow(non_snake_case)]
    fn publishAnalysis(&mut self, snapshot: GroupingSnapshot) {
        self.reconcileHistory(&snapshot);
        self.request_id = Some(snapshot.request_id);
        self.snapshot = Some(snapshot);
        self.route = AppRoute::Groups;
        self.failure = None;
        self.dialog = None;
        self.keep_selected_day();
        self.reveal_group_focus();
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
        self.group_focus = day.groups().iter().position(|item| item.group_id == group_id);
        self.reveal_group_focus();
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
        if self.dialog.is_some() || self.route != AppRoute::Review {
            return;
        }
        let Some(group) = self.current_group() else {
            return;
        };
        let decision = to_decision(decision);
        if let Some(message) = self.delete_block_reason(decision) {
            self.notice = Some(message);
            return;
        }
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

    pub fn template_ready(&self) -> bool {
        let Some(AppDialog::Template { left, right }) = &self.dialog else { return false; };
        [left, right].into_iter().all(|id| self.thumbnail_key(id).and_then(|key| self.thumbnail(&key)).is_some_and(|value| value.is_ok()))
    }

    pub fn decision_enabled(&self, decision: ReviewKeyDecision) -> bool {
        self.route == AppRoute::Review && self.current_group().is_some() && self.delete_block_reason(to_decision(decision)).is_none()
    }

    fn choose_template(&mut self, side: TemplateSide) {
        if self.current_group().is_none() || !self.template_ready() {
            return;
        }
        let (Some(left), Some(right)) = (self.keep_both_left.clone(), self.keep_both_right.clone()) else {
            return;
        };
        if !matches!(&self.dialog, Some(AppDialog::Template { left: a, right: b }) if a == &left && b == &right) { return; }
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
        self.markProgressDirty();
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
        self.markProgressDirty();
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
        self.markProgressDirty();
    }

    fn toggle_favorites(&mut self) {
        if self.route != AppRoute::Preview {
            return;
        }
        let order = self.preview_order();
        set_favorites_only(!self.viewer.favorites_only, &order, &mut self.viewer, &self.reviews);
        self.sync_slots();
        self.markProgressDirty();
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
        self.markProgressDirty();
    }

    fn rotate(&mut self, degrees: i32) {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Review) {
            return;
        }
        let next = if self.route == AppRoute::Review && self.is_comparing() {
            let Some(group) = self.selected_group.clone() else {
                return;
            };
            let next = (self.rotation_degrees(&group) + degrees).rem_euclid(360);
            self.group_rotations.retain(|(id, _)| id != &group);
            self.group_rotations.push((group, next));
            next
        } else if let Some(id) = self.canvas_photo_id() {
            let next = (self.rotation_degrees(&id) + degrees).rem_euclid(360);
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

    pub fn can_switch_source(&self) -> bool {
        let visible = self.visible_photos();
        let count = if self.is_comparing() { 2 } else { 1 };
        visible.iter().take(count).any(|photo| fixed_source(photo).is_none())
    }

    fn set_source(&mut self, source: DisplaySource) {
        if !matches!(self.route, AppRoute::Preview | AppRoute::Review) {
            return;
        }
        if !self.can_switch_source() {
            return;
        }
        self.source = source;
        self.sync_slots();
    }

    fn back(&mut self) {
        if self.dialog.is_some() {
            return;
        }
        match self.route {
            AppRoute::Review | AppRoute::Buffer => {
                self.route = AppRoute::Groups;
                self.dialog = None;
            }
            AppRoute::Groups | AppRoute::Preview => {
                self.writeProgressHistory();
                self.route = AppRoute::Home;
            }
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

    pub(crate) fn cancel_analysis_request(&mut self) {
        if self.route == AppRoute::Analysis { self.cancel(); }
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
            if let Some(snapshot) = &self.snapshot {
                self.request_id = Some(snapshot.request_id);
                self.route = AppRoute::Groups;
                return;
            }
            self.request_id = None;
            self.route = AppRoute::Home;
            self.open_current_mode();
        }
    }

    fn sheet_open(&self) -> bool {
        self.full_text.is_some() || self.review.is_some()
    }

    fn close_top_sheet(&mut self) {
        self.full_text = None;
        self.full_offset = 0;
        self.review = None;
    }

    fn dismiss_dialog(&mut self) {
        self.close_top_sheet();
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
                self.confirm = None;
                self.trash = None;
                self.dialog = None;
            }
            Some(AppDialog::TrashResult { .. }) => {
                self.trash = None;
                self.confirm = None;
                self.dialog = None;
            }
            Some(AppDialog::TrashExecuting { .. }) => {}
            Some(AppDialog::Recovery) => {
                self.dialog = None;
                self.recovery = pickpick_platform::Recovery::default();
            }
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
        self.startNewAnalysis();
    }

    fn open_current_mode(&mut self) {
        let Some(library_id) = self.manifest.as_ref().map(|manifest| manifest.library_id.clone()) else {
            return;
        };
        let dialog_id = self.next_id();
        self.dialog_id = Some(dialog_id);
        self.mode_offset = 0;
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
        if let Some(message) = &self.library_stale {
            self.notice = Some(format!("{message} 请重新导入。"));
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
        let mut similar_number = 0;
        for group in day.groups() {
            let title = if group.kind == GroupKind::Similar {
                similar_number += 1;
                format!("相似组 {similar_number:02}")
            } else {
                "正常照片".to_string()
            };
            for id in &group.member_ids {
                let state = self.reviews.photo(id);
                if state.disposition != Disposition::Deleted && !self.residual_ids.contains(id) {
                    continue;
                }
                let photo = self.photo(id);
                let file_count = photo.map(|item| item.files.len()).unwrap_or(0);
                let blocked = self.image_blocked.contains(id);
                let names = photo
                    .map(|item| item.files.iter().map(|file| file.relative_name.clone()).collect::<Vec<_>>())
                    .unwrap_or_default();
                let other_side = photo
                    .and_then(|item| hidden_side(item, self.source))
                    .unwrap_or_default();
                rows.push(TrashRow {
                    photo_id: id.clone(),
                    display_name: self.display_name(id),
                    group_title: title.clone(),
                    file_count,
                    relative_names: names,
                    other_side,
                    conflict: state.liked,
                    residual: self.residual_ids.contains(id),
                    image_blocked: blocked,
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
                    .filter(|id| rows.iter().any(|row| row.photo_id == **id && row.selectable()))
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
            list_offset: previous.as_ref().map(|trash| trash.list_offset).unwrap_or(0),
            frozen_names: previous.as_ref().map(|trash| trash.frozen_names.clone()).unwrap_or_default(),
            frozen_photos: previous.as_ref().map(|trash| trash.frozen_photos).unwrap_or(0),
            frozen_files: previous.as_ref().map(|trash| trash.frozen_files).unwrap_or(0),
            album_name: previous.as_ref().map(|trash| trash.album_name.clone()).unwrap_or_default(),
            space_note: previous.as_ref().map(|trash| trash.space_note.clone()).unwrap_or_default(),
            protect_dir: previous.as_ref().map(|trash| trash.protect_dir.clone()).unwrap_or_default(),
            operation_token: previous.as_ref().map(|trash| trash.operation_token.clone()).unwrap_or_default(),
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
        if !row.selectable() {
            return;
        }
        if !trash.selected.insert(photo_id.to_string()) {
            trash.selected.remove(photo_id);
        }
    }

    fn toggle_trash_selection(&mut self, group: Option<&str>) {
        let Some(trash) = &mut self.trash else { return; };
        if trash.phase != TrashPhase::Manifest { return; }
        let (selected, available) = trash.selection_state(group);
        for row in &trash.rows {
            if !row.selectable() || group.is_some_and(|title| title != row.group_title) { continue; }
            if selected == available {
                trash.selected.remove(&row.photo_id);
            } else {
                trash.selected.insert(row.photo_id.clone());
            }
        }
    }

    pub fn confirmation_bytes(&self) -> Option<u64> {
        self.confirm.as_ref().map(|credential| credential.targets.iter().map(|target| target.byte_size).sum())
    }

    fn return_to_manifest(&mut self) {
        self.close_top_sheet();
        self.confirm = None;
        let ids = self.trash.as_ref().map(|trash| (trash.manifest_id, trash.operation_id));
        if let Some((manifest_id, operation_id)) = ids {
            if let Some(trash) = &mut self.trash {
                trash.phase = TrashPhase::Manifest;
                trash.frozen_names.clear();
                trash.list_offset = 0;
            }
            self.dialog = Some(AppDialog::TrashManifest { manifest_id, operation_id });
        }
    }

    fn trash_confirm(&mut self) {
        if self.route != AppRoute::Groups || !matches!(self.dialog, Some(AppDialog::TrashManifest { .. })) {
            self.notice = Some("请先在分组页打开清单".to_string());
            return;
        }
        if self.library_stale.is_some() {
            self.notice = Some("图库已变化，请重新导入后再核对".to_string());
            return;
        }
        let Some(trash) = self.trash.clone() else {
            return;
        };
        if trash.phase != TrashPhase::Manifest || trash.selected.is_empty() {
            self.notice = Some("请先勾选要移入的照片".to_string());
            return;
        }
        let Some(imported) = self.imported.clone() else {
            self.notice = Some("当前图库不能移动文件".to_string());
            return;
        };
        let Some(manifest) = self.manifest.clone() else {
            return;
        };
        if !trash.selected.is_disjoint(&self.residual_ids) {
            self.notice = Some("配对残留须先复核原图，再重新标记".to_string());
            return;
        }
        let targets = match credential_targets(&manifest, &imported, &trash.selected, &self.reviews, &self.image_blocked) {
            Ok(targets) => targets,
            Err(message) => {
                self.notice = Some(message);
                return;
            }
        };
        let operation_id = self.next_id();
        let token = match pickpick_platform::new_token() {
            Ok(token) => token,
            Err(message) => {
                self.notice = Some(message);
                return;
            }
        };
        if let Err(message) = disk_matches_targets(&imported, &targets) {
            self.notice = Some(message);
            return;
        }
        let bytes = targets.iter().map(|target| target.byte_size).sum();
        let space_note = pickpick_platform::confirm_notice(&imported.root, bytes);
        let protect_dir = pickpick_platform::planned_protect_dir(&imported.root, &token).unwrap_or_default();
        let photo_ids: Vec<String> = targets.iter().map(|target| target.photo_id.clone()).collect::<BTreeSet<_>>().into_iter().collect();
        self.notice = None;
        self.confirm = Some(ConfirmCredential {
            library_id: manifest.library_id.clone(),
            revision: self.revision,
            root: imported.root.clone(),
            day_key: trash.day_key.clone(),
            manifest_id: trash.manifest_id,
            operation_id,
            token: token.clone(),
            photo_ids,
            targets: targets.clone(),
        });
        if let Some(trash) = &mut self.trash {
            trash.phase = TrashPhase::Confirm;
            trash.operation_id = operation_id;
            trash.list_offset = 0;
            trash.frozen_names = targets.iter().map(|target| target.relative_name.clone()).collect();
            trash.frozen_photos = targets.iter().map(|target| target.photo_id.clone()).collect::<BTreeSet<_>>().len();
            trash.frozen_files = targets.len();
            trash.album_name = manifest.name.clone();
            trash.space_note = format!("{space_note} 保护目录：{protect_dir}");
            trash.protect_dir = protect_dir;
            trash.operation_token = token;
        }
        self.dialog = Some(AppDialog::TrashConfirm {
            manifest_id: trash.manifest_id,
            operation_id,
        });
    }

    fn trash_execute(&mut self, operation_id: SessionId) {
        let Some(credential) = self.confirm.clone() else {
            self.notice = Some("执行凭据已失效，请重新核对".to_string());
            return;
        };
        if let Err(message) = self.credential_matches(&credential, operation_id) {
            self.notice = Some(message);
            self.return_to_manifest();
            return;
        }
        self.confirm = None;
        let manifest_id = credential.manifest_id;
        if let Some(trash) = &mut self.trash {
            trash.phase = TrashPhase::Executing;
        }
        self.dialog = Some(AppDialog::TrashExecuting {
            manifest_id,
            operation_id,
        });
        let Some(imported) = self.imported.clone() else {
            self.finish_trash_result(manifest_id, operation_id, 0, vec!["没有可移动的图库".to_string()], Vec::new());
            return;
        };
        let request = pickpick_platform::ProtectRequest {
            token: credential.token.clone(),
            library_id: credential.library_id.clone(),
            day_key: credential.day_key.clone(),
            root: credential.root.clone(),
            targets: credential.targets.clone(),
        };
        if self.before_operation.as_ref().is_some_and(|ready| !ready(self)) {
            self.finish_trash_result(manifest_id, operation_id, 0, vec!["已取消，未移动原件".to_string()], Vec::new());
            return;
        }
        let report = pickpick_platform::run_cancellable(&request, pickpick_platform::StopAfter::RunToEnd, self.work_cancel.as_deref());
        self.accept_protect_report(imported, manifest_id, operation_id, report);
    }

    fn accept_protect_report(&mut self, imported: ImportedFolder, manifest_id: SessionId, operation_id: SessionId, report: pickpick_platform::ProtectReport) {
        let mut lines = Vec::new();
        if !report.notice.is_empty() {
            lines.push(report.notice.clone());
        }
        let mut recorded = Vec::new();
        let mut moved = Vec::new();
        for file in &report.files {
            lines.push(protect_line(file));
            if file.stage == "staged" {
                moved.push(file.relative_name.clone());
                recorded.push(RecordedTrashItem {
                    photo_id: file.photo_id.clone(),
                    display_name: file.display_name.clone(),
                    relative_name: file.relative_name.clone(),
                    original_path: file.original_path.clone(),
                    recycle_path: if file.recycle_parsing.is_empty() { None } else { Some(file.recycle_parsing.clone()) },
                    staged_path: file.staged_path.clone(),
                    byte_size: file.byte_size,
                    restored: false,
                });
            }
        }
        if report.disk_changed || !moved.is_empty() {
            if let Some(manifest) = self.manifest.clone() {
                self.pre_delete = Some(PreDeleteState {
                    operation_id,
                    imported,
                    residual_ids: self.residual_ids.clone(),
                    moved: moved.iter().cloned().collect(),
                    restored: BTreeSet::new(),
                    note: self.notice.clone(),
                    manifest,
                    snapshot: self.snapshot.clone(),
                    reviews: self.reviews.clone(),
                    revision: self.revision,
                });
                self.invalidate_disk_view("文件操作已完成，正在重新核对图库".to_string());
                self.reconcile_disk();
                if let Some(message) = &self.notice { lines.push(message.clone()); }
            }
        }
        self.protect_dir_available = !report.protect_dir.is_empty() && std::path::Path::new(&report.protect_dir).is_dir();
        if let Some(trash) = &mut self.trash {
            trash.protect_dir = report.protect_dir.clone();
            trash.operation_token = report.operation_token.clone();
        }
        self.finish_trash_result(manifest_id, operation_id, moved.len(), lines, recorded);
    }

    fn credential_matches(&self, credential: &ConfirmCredential, operation_id: SessionId) -> Result<(), String> {
        if self.library_stale.is_some() || credential.photo_ids.iter().any(|id| self.residual_ids.contains(id)) {
            return Err("图库已过期或有未复核残留，旧凭据已失效".to_string());
        }
        if self.route != AppRoute::Groups {
            return Err("当前不在分组页，旧的执行动作已失效".to_string());
        }
        if self.dialog
            != Some(AppDialog::TrashConfirm {
                manifest_id: credential.manifest_id,
                operation_id: credential.operation_id,
            })
        {
            return Err("确认弹窗已变化，请重新核对".to_string());
        }
        if operation_id != credential.operation_id {
            return Err("执行按钮与当前确认不是同一次操作".to_string());
        }
        let manifest = self.manifest.as_ref().ok_or_else(|| "图库已关闭，请重新核对".to_string())?;
        if manifest.library_id != credential.library_id || self.revision != credential.revision {
            return Err("图库版本已变化，请重新核对".to_string());
        }
        if self.selected_day.as_deref() != Some(credential.day_key.as_str()) {
            return Err("所选日期已变化，请重新核对".to_string());
        }
        let imported = self.imported.as_ref().ok_or_else(|| "图库已关闭，请重新核对".to_string())?;
        if imported.root.volume_serial != credential.root.volume_serial || imported.root.file_id != credential.root.file_id {
            return Err("导入根目录身份已变化，请重新导入".to_string());
        }
        let trash = self.trash.as_ref().ok_or_else(|| "清单已关闭，请重新核对".to_string())?;
        if trash.manifest_id != credential.manifest_id || trash.phase != TrashPhase::Confirm {
            return Err("清单阶段已变化，请重新核对".to_string());
        }
        let frozen_ids = credential.photo_ids.iter().cloned().collect::<BTreeSet<_>>();
        if frozen_ids != trash.selected {
            return Err("勾选与冻结的照片不一致，请重新核对".to_string());
        }
        let rebuilt = credential_targets(manifest, imported, &trash.selected, &self.reviews, &self.image_blocked)
            .map_err(|_| "清单内容已变化，请重新核对".to_string())?;
        if !same_targets(&rebuilt, &credential.targets) {
            return Err("冻结目标与当前清单不一致，请重新核对".to_string());
        }
        disk_matches_targets(imported, &credential.targets)?;
        Ok(())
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
                trash.restore_lines = vec!["没有可放回的暂存原件".to_string()];
            }
            return;
        }
        if trash.recorded.iter().all(|item| item.restored) { return; }
        self.dialog = Some(AppDialog::TrashExecuting { manifest_id: trash.manifest_id, operation_id: trash.operation_id });
        if self.before_operation.as_ref().is_some_and(|ready| !ready(self)) {
            self.dialog = Some(AppDialog::TrashResult { manifest_id: trash.manifest_id, operation_id: trash.operation_id });
            return;
        }
        let mut lines = Vec::new();
        let mut restored = BTreeSet::new();
        let mut recorded = trash.recorded.clone();
        let mut needs_reconcile = false;
        for item in &mut recorded {
            if self.cancel_requested() { lines.push("已停止，后续原件留待显式放回".to_string()); break; }
            if item.restored {
                lines.push(format!("{} 已归位，未再次移动", item.relative_name));
                continue;
            }
            let report = pickpick_platform::restore_one(&trash.operation_token, &item.relative_name, pickpick_platform::StopAfter::RunToEnd);
            lines.push(format!("{}：{}", item.relative_name, report.note));
            needs_reconcile = true;
            if report.stage == "restored" {
                item.restored = true;
                restored.insert(item.relative_name.clone());
            }
        }
        if needs_reconcile {
            if let Some(pre) = &mut self.pre_delete { pre.restored.extend(restored); }
            self.invalidate_disk_view("放回结果待核对，已暂停当前图库".to_string());
            self.reconcile_disk();
            if let Some(message) = &self.notice { lines.push(message.clone()); }
        }
        if let Some(trash) = &mut self.trash {
            trash.restore_lines = lines;
            trash.recorded = recorded;
        }
        self.dialog = Some(AppDialog::TrashResult { manifest_id: trash.manifest_id, operation_id: trash.operation_id });
    }

    fn review_original(&mut self, photo_id: &str) {
        self.sheet_generation = self.sheet_generation.wrapping_add(1);
        let Some(photo) = self.photo(photo_id).cloned() else {
            self.fail_review(photo_id, "找不到要复核的照片".to_string(), vec![format!("复核 {photo_id}"), "找不到要复核的照片".to_string()]);
            return;
        };
        let mut lines = vec![format!("复核照片 {}", photo.display_name)];
        if let Some(other) = hidden_side(&photo, self.source) {
            lines.push(format!("未显示的另一侧：{other}"));
        }
        for file in &photo.files {
            lines.push(format!("{} {}", file.relative_name, file.path));
        }
        let source = effective_source(&photo, self.source);
        let file = source_file(&photo, source);
        let Some(file) = file else {
            let message = if source == DisplaySource::Raw {
                RAW_DEVELOP_FAILED.to_string()
            } else {
                "没有可解码的 JPG 原图".to_string()
            };
            lines.push(message.clone());
            self.fail_review(&photo.id, message, lines);
            return;
        };
        lines.push(format!("复核来源 {}", file.relative_name));
        if let Err(message) = self.source_matches(&photo, file) {
            lines.push(message.clone());
            self.fail_review(&photo.id, message, lines);
            return;
        }
        let decoded = self.load_verified(&photo, source);
        match decoded {
            Ok(image) => {
                let thumb = downsample(&image, 160);
                if thumb.0 == 0 || thumb.1 == 0 || thumb.0 > 160 || thumb.1 > 160 {
                    let message = format!("缩略图尺寸无效 {}×{}", thumb.0, thumb.1);
                    lines.push(message.clone());
                    self.fail_review(&photo.id, message, lines);
                    return;
                }
                lines.push(format!("已解码 {} {}×{}，缩略图 {}×{}", file.relative_name, image.width, image.height, thumb.0, thumb.1));
                self.image_blocked.remove(&photo.id);
                if self.residual_ids.remove(&photo.id) {
                    lines.push("配对残留复核成功。如需移入，请重新标记并手动勾选。".to_string());
                }
                self.review = Some(OriginalReview {
                    photo_id: photo.id.clone(),
                    failure: String::new(),
                    width: thumb.0,
                    height: thumb.1,
                    rgba: thumb.2,
                });
                self.full_text = Some(lines.join("\n"));
                self.full_offset = 0;
                self.notice = Some(format!("已在清单上方显示 {} 的缩略图", photo.display_name));
                self.rebuild_trash();
            }
            Err(message) => {
                lines.push(format!("解码失败：{message}"));
                self.fail_review(&photo.id, message, lines);
            }
        }
    }

    fn load_verified(&self, photo: &PhotoAsset, source: DisplaySource) -> Result<RgbaImage, String> {
        self.load_verified_scaled(photo, source, 0)
    }

    fn load_verified_scaled(&self, photo: &PhotoAsset, source: DisplaySource, max_long_edge: i32) -> Result<RgbaImage, String> {
        let Some(file) = source_file(photo, source) else {
            return load_requested_scaled(photo, source, max_long_edge, |_| Err("没有匹配的源文件".to_string()));
        };
        if photo.sample.is_some() {
            return load_requested_scaled(photo, source, max_long_edge, |_| Err("示例没有磁盘原图".to_string()));
        }
        // Retain a read handle without write/delete sharing for both JPEG and RAW.
        let locked = fs::OpenOptions::new().read(true).share_mode(1).open(&file.path)
            .map_err(|error| format!("无法读取原图：{}（{error}）", file.relative_name))?;
        self.source_matches(photo, file)?;
        let read = |_: &str| {
            let mut bytes = Vec::new();
            bytes.try_reserve_exact(file.version.byte_size as usize).map_err(|_| "没有足够内存读取原图".to_string())?;
            (&locked).take(file.version.byte_size.saturating_add(1)).read_to_end(&mut bytes)
                .map_err(|error| format!("无法读取原图：{error}"))?;
            if bytes.len() as u64 != file.version.byte_size { return Err("原图长度已变化".to_string()); }
            Ok(bytes)
        };
        let image = if max_long_edge > 0 {
            load_requested_scaled(photo, source, max_long_edge, read)
        } else {
            load_requested(photo, source, read)
        }?;
        self.source_matches(photo, file)?;
        Ok(image)
    }

    pub(crate) fn thumbnail_key(&self, photo_id: &str) -> Option<ThumbnailKey> {
        let photo = self.photo(photo_id)?;
        let source = effective_source(photo, DisplaySource::Jpeg);
        Some(ThumbnailKey {
            library_id: photo.library_id.clone(), revision: self.revision.0, photo_id: photo.id.clone(), source,
            content_version: source_file(photo, source).map_or(0, |file| file.content_version),
        })
    }

    pub(crate) fn thumbnail(&self, key: &ThumbnailKey) -> Option<&Thumbnail> {
        self.thumbnails.get(key)
    }

    pub(crate) fn reconcile_thumbnails(&mut self, visible: &[ThumbnailKey]) {
        self.thumbnails.retain_revision(self.revision.0);
        for key in visible {
            if self.thumbnails.get(key).is_none() { continue; }
            let result = self.photo(&key.photo_id).and_then(|photo| source_file(photo, key.source).map(|file| (photo, file)))
                .filter(|(photo, _)| photo.sample.is_none())
                .map(|(photo, file)| self.source_matches(photo, file));
            if let Some(Err(message)) = result {
                self.thumbnails.insert(key.clone(), Err(message));
            } else {
                self.thumbnails.touch(key);
            }
        }
    }

    pub(crate) fn load_thumbnail(&mut self, key: &ThumbnailKey) {
        if self.thumbnail_key(&key.photo_id).as_ref() != Some(key) { return; }
        let result = self.photo(&key.photo_id).ok_or_else(|| "找不到照片".to_string()).and_then(|photo| {
            let image = self.load_verified_scaled(photo, key.source, THUMBNAIL_LONG_EDGE)?;
            let (width, height, rgba) = crate::canvas::resize_rgba(&image.rgba, image.width, image.height, THUMBNAIL_LONG_EDGE as u32)?;
            Ok(std::sync::Arc::new(RgbaImage { width, height, rgba }))
        });
        self.thumbnails.insert(key.clone(), result);
    }

    fn source_matches(&self, photo: &PhotoAsset, file: &pickpick_core::SourceFile) -> Result<(), String> {
        let imported = self.imported.as_ref().ok_or_else(|| "当前图库不能复核，未读取像素".to_string())?;
        let tracked = imported
            .sources
            .iter()
            .find(|source| source.photo_id == photo.id && source.relative_name == file.relative_name)
            .ok_or_else(|| format!("{}：缺少完整追踪，未读取像素", file.relative_name))?;
        if file.content_version != tracked.content_version
            || file.version.device != tracked.identity.volume_serial
            || file.version.inode != tracked.identity.low_inode()
            || file.version.byte_size != tracked.byte_size
            || file.version.modified != tracked.modified
            || file.version.changed != tracked.changed
        {
            return Err(format!("{}：清单版本与追踪不一致，未读取像素", file.relative_name));
        }
        let observed = pickpick_platform::probe_image_child(&imported.root, &file.relative_name)
            .map_err(|error| format!("{}：无法读取磁盘（{}），未读取像素", file.relative_name, error.message))?;
        if !observed.exists
            || observed.is_reparse
            || !observed.is_regular_file
            || observed.number_of_links != 1
            || observed.identity != tracked.identity
            || observed.byte_size != tracked.byte_size
            || observed.modified != tracked.modified
            || observed.changed != tracked.changed
            || observed.parent.volume_serial != imported.root.volume_serial
            || observed.parent.file_id != imported.root.file_id
        {
            return Err(format!("{}：磁盘文件与清单版本不一致，未读取像素", file.relative_name));
        }
        Ok(())
    }

    fn fail_review(&mut self, photo_id: &str, failure: String, lines: Vec<String>) {
        self.image_blocked.insert(photo_id.to_string());
        if let Some(trash) = &mut self.trash {
            trash.selected.remove(photo_id);
        }
        self.review = Some(OriginalReview {
            photo_id: photo_id.to_string(),
            failure: failure.clone(),
            width: 0,
            height: 0,
            rgba: Vec::new(),
        });
        self.full_text = Some(lines.join("\n"));
        self.full_offset = 0;
        self.notice = Some(format!("复核失败：{failure}"));
        self.rebuild_trash();
    }

    fn open_protect_dir(&mut self) {
        let path = self.trash.as_ref().map(|trash| trash.protect_dir.clone()).unwrap_or_default();
        if let Err(message) = pickpick_platform::open_recorded_dir(&path) {
            self.notice = Some(message);
        }
    }

    fn retry_protect(&mut self, token: String, relative: String) {
        if self.dialog != Some(AppDialog::Recovery) || self.cancel_requested() { return; }
        let displayed = (token, relative);
        let latest = pickpick_platform::recovery();
        if self.recovery.candidate.as_ref() != Some(&displayed) || latest.candidate.as_ref() != Some(&displayed) || latest.original != self.recovery.original {
            self.recovery = latest;
            self.notice = Some("下一份保护记录已变化，请重新核对。此次未移动文件。".to_string());
            return;
        }
        if self.cancel_requested() { return; }
        let report = pickpick_platform::restore_one(&displayed.0, &displayed.1, pickpick_platform::StopAfter::RunToEnd);
        let note = if report.stage == "restored" {
            format!("已将 {} 放回原处。回收站中的副本已保留。", displayed.1)
        } else {
            format!("{} 放回失败。{}", displayed.1, report.note)
        };
        self.recovery = pickpick_platform::recovery();
        if self.imported.is_some() && self.manifest.is_some() {
            self.pre_delete = None;
            self.invalidate_disk_view(format!("{note} 请重新导入以核对恢复后的文件"));
        } else {
            self.notice = Some(note);
        }
    }

    fn delete_block_reason(&self, decision: Decision) -> Option<String> {
        let victims = match decision {
            Decision::Delete => self.head_ids().into_iter().take(1).collect::<Vec<_>>(),
            Decision::DeleteBoth => self.head_ids().into_iter().take(2).collect::<Vec<_>>(),
            Decision::KeepLeft => self.head_ids().into_iter().skip(1).take(1).collect::<Vec<_>>(),
            Decision::KeepRight => self.head_ids().into_iter().take(1).collect::<Vec<_>>(),
            Decision::Keep | Decision::KeepBoth | Decision::LikeAndKeep => return None,
        };
        for id in victims {
            if let Some(message) = self.image_gate(&id) {
                return Some(message);
            }
        }
        None
    }

    fn image_gate(&self, photo_id: &str) -> Option<String> {
        if self.residual_ids.contains(photo_id) {
            return Some("配对仅剩一侧，请先在清单复核原图，再标记待删除".to_string());
        }
        if self.image_blocked.contains(photo_id) {
            return Some(format!("{} 的图像尚未重新复核，不能标记待删除", self.display_name(photo_id)));
        }
        let heads = self.head_ids();
        let Some(index) = heads.iter().position(|id| id == photo_id) else {
            return Some(format!("{} 不在当前复核槽位，不能标记待删除", self.display_name(photo_id)));
        };
        if index >= self.slots.len() {
            return Some(format!("{} 超出当前图像槽位，不能标记待删除", self.display_name(photo_id)));
        }
        let Some(photo) = self.photo(photo_id) else {
            return Some(format!("{} 没有与当前修订一致的图像，不能标记待删除", self.display_name(photo_id)));
        };
        let source = effective_source(photo, self.source);
        let slot = &self.slots[index];
        let Some(key) = slot.key.as_ref() else {
            return Some(format!("{} 的槽位还没有本次来源的图像，不能标记待删除", self.display_name(photo_id)));
        };
        if self.slots.iter().enumerate().any(|(other, other_slot)| {
            other != index && other_slot.key.as_ref().map(|item| item.photo_id.as_str()) == Some(photo_id)
        }) {
            return Some(format!("{} 的图像槽位顺序不一致，不能标记待删除", self.display_name(photo_id)));
        }
        if key.library_id != photo.library_id || key.revision != self.revision.0 || key.photo_id != photo_id || key.source != source
            || key.content_version != source_file(photo, source).map(|file| file.content_version).unwrap_or(0)
            || slot.rgba.is_none() || slot.failure.is_some() {
            return Some(format!("{} 的图像槽位、来源或修订不一致，不能标记待删除", self.display_name(photo_id)));
        }
        None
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

    pub fn is_residual(&self, id: &str) -> bool {
        self.residual_ids.contains(id)
    }

    pub fn can_reconcile(&self) -> bool {
        self.library_stale.is_some() && self.pre_delete.is_some()
    }

    pub fn stale_notice(&self) -> Option<&str> {
        self.library_stale.as_deref()
    }

    fn invalidate_disk_view(&mut self, message: String) {
        self.resetLibraryHistory();
        self.cancel_pointer();
        self.confirm = None;
        self.stop_analysis();
        self.request_id = None;
        self.revision = self.next_id();
        self.library_stale = Some(message.clone());
        self.notice = Some(message.clone());
        self.route = AppRoute::Failure;
        self.failure = Some(FailureState { message, input_changed: true });
        self.snapshot = None;
        self.manifest = None;
        self.viewer = ViewerState::default();
        self.selected_group = None;
        self.review = None;
        self.full_text = None;
        self.slots.iter_mut().for_each(TextureSlot::invalidate);
        if let Some(trash) = &mut self.trash { trash.selected.clear(); }
    }

    fn reconcile_disk(&mut self) {
        let Some(imported) = self.imported.as_ref() else { return; };
        let mut options = ScanOptions::with_zone(imported.zone);
        options.cancel = self.work_cancel.clone();
        let scanned = scan_directory(&imported.folder, &options)
            .map_err(|error| format!("重扫失败：{}", error.message));
        if let Err(message) = scanned.and_then(|library| self.publish_reconciled(library)) {
            self.invalidate_disk_view(message);
        }
        if let Some(trash) = &mut self.trash {
            if let Some(message) = &self.library_stale {
                trash.result_lines.push(format!("图库已暂停：{message}。请重试核对或重新导入。"));
            } else if let Some(note) = &self.notice {
                trash.result_lines.push(note.clone());
            }
        }
    }

    fn publish_reconciled(&mut self, scanned: ScannedLibrary) -> Result<(), String> {
        let pre = self.pre_delete.as_ref().ok_or_else(|| "缺少操作前的图库快照".to_string())?;
        if scanned.root.identity() != pre.imported.root.identity() || scanned.manifest.library_id != pre.manifest.library_id {
            return Err("图库根目录身份已变化，已暂停旧图库".to_string());
        }
        // A rename updates the change time, but never grants permission to
        // adopt an unrelated object with the same name or a different root.
        let removed: BTreeSet<_> = pre.moved.difference(&pre.restored).cloned().collect();
        let expected: std::collections::BTreeMap<_, _> = pre.imported.sources.iter()
            .filter(|source| !removed.contains(&source.relative_name))
            .map(|source| (source.relative_name.as_str(), source)).collect();
        if expected.len() != scanned.sources.len() { return Err("重扫文件数量与本次操作不符".to_string()); }
        for file in &scanned.sources {
            let old = expected.get(file.relative_name.as_str()).ok_or_else(|| format!("出现计划外的文件 {}", file.relative_name))?;
            if old.identity != file.identity || old.byte_size != file.byte_size || old.modified != file.modified
                || old.number_of_links != file.number_of_links
                || (!pre.restored.contains(&file.relative_name) && old.content_version != file.content_version) {
                return Err(format!("{} 的身份或版本与本次操作不符", file.relative_name));
            }
        }
        verify_library(&scanned).map_err(|error| error.message)?;
        let revision = self.next_id();
        let pre = self.pre_delete.as_ref().ok_or_else(|| "缺少操作前的图库快照".to_string())?;
        let (manifest, snapshot, reviews, mut residual, note) = if removed.is_empty() && !pre.restored.is_empty() {
            let plan = build_trash_restore(&TrashRestoreInput {
                operation_id: pre.operation_id,
                library_id: pre.manifest.library_id.clone(),
                old_revision: pre.revision,
                old_root: pre.manifest.root.clone(),
                scanned: scanned.manifest,
                pre_delete_library: Some(AcceptedLibrary { manifest: pre.manifest.clone(), revision: pre.revision }),
                pre_delete_snapshot: pre.snapshot.clone(),
                pre_delete_reviews: pre.reviews.clone(),
                pre_delete_photos: pre.manifest.photos.clone(),
                pre_delete_residual_photo_ids: pre.residual_ids.clone(),
                pre_delete_note: pre.note.clone(),
                restored_relative_names: pre.restored.clone(),
                new_revision: revision,
            });
            match plan {
                TrashRestorePlan::Ready(result) => (result.manifest, result.snapshot, result.reviews, result.residual_photo_ids, result.note),
                TrashRestorePlan::Invalid { message } => return Err(message),
            }
        } else {
            let plan = build_trash_publish(&TrashPublishInput {
                operation_id: pre.operation_id,
                library_id: pre.manifest.library_id.clone(),
                old_revision: pre.revision,
                old_root: pre.manifest.root.clone(),
                old_manifest: pre.manifest.clone(),
                old_photos: pre.manifest.photos.clone(),
                old_snapshot: pre.snapshot.clone(),
                old_reviews: pre.reviews.clone(),
                scanned: scanned.manifest,
                moved_relative_names: removed,
                new_revision: revision,
            });
            match plan {
                TrashPublishPlan::Ready(result) => (result.manifest, result.snapshot, result.reviews, result.residual_photo_ids, result.note),
                TrashPublishPlan::RootChanged { message } | TrashPublishPlan::Invalid { message, .. } => return Err(message),
            }
        };
        let original_files: std::collections::BTreeMap<_, _> = pre.manifest.photos.iter()
            .flat_map(|photo| photo.files.iter().map(move |file| (&file.relative_name, photo)))
            .collect();
        for photo in &manifest.photos {
            if photo.files.iter().any(|file| original_files.get(&file.relative_name).is_some_and(|old| {
                pre.residual_ids.contains(&old.id) || old.files.len() > photo.files.len()
            })) { residual.insert(photo.id.clone()); }
        }
        let mut reviews = reviews;
        reviews.clear_selected_delete_marks(&residual.iter().cloned().collect::<Vec<_>>());
        self.residual_ids = residual;
        self.image_blocked = self.residual_ids.clone();
        self.manifest = Some(manifest);
        self.snapshot = Some(snapshot);
        self.reviews = reviews;
        self.revision = revision;
        self.imported = Some(ImportedFolder { folder: pre.imported.folder.clone(), root: scanned.root, sources: scanned.sources, zone: pre.imported.zone });
        self.refreshHistoryManifest();
        self.library_stale = None;
        self.failure = None;
        self.route = AppRoute::Groups;
        self.notice = Some(if self.residual_ids.is_empty() { note } else {
            format!("{note} · {} 张配对残留须复核原图", self.residual_ids.len())
        });
        self.selected_group = None;
        self.group_focus = None;
        self.group_offset = 0;
        self.keep_selected_day();
        self.reveal_group_focus();
        Ok(())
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
            head_ids: match self.route {
                AppRoute::Preview => self.viewer.photo_id.clone().into_iter().collect(),
                AppRoute::Groups => self.selected_day.iter().cloned().chain(self.group_focus.map(|index| index.to_string())).collect(),
                _ => self.head_ids(),
            },
        }
    }

    fn rules_dialog(&self) -> Option<DialogKind> {
        // A detail sheet has its own press context even when the page has no parent dialog.
        if self.sheet_open() {
            return Some(DialogKind::Mode { cancel_on_escape: false, identity: format!("detail-{}", self.sheet_generation) });
        }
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
            AppDialog::Recovery => DialogKind::Recovery,
            AppDialog::History => DialogKind::History,
        })
    }

    pub fn fail_texture(&mut self, index: usize, message: String) {
        let Some(slot) = self.slots.get_mut(index) else { return; };
        if let Some(key) = &slot.key {
            self.image_blocked.insert(key.photo_id.clone());
        }
        slot.clear_pixels();
        slot.failure = Some(message);
    }

    fn sync_slots(&mut self) {
        let plan = self.slot_plan();
        for (slot, target) in self.slots.iter_mut().zip(&plan) {
            if slot.key.as_ref() != target.as_ref().map(|item| &item.key) { slot.invalidate(); }
        }
        if plan.iter().enumerate().any(|(index, item)| item.is_some() && self.slots[index].key.is_none()) {
            if let Some(publish) = &self.before_operation { publish(self); }
        }
        for index in 0..2 {
            let Some(item) = plan[index].clone() else {
                self.slots[index].invalidate();
                continue;
            };
            let same = self.slots[index].key.as_ref() == Some(&item.key)
                && (self.slots[index].rgba.is_some() || self.slots[index].failure.is_some());
            if self.reject_changed_source(&item.photo, item.source) {
                return;
            }
            if same {
                continue;
            }
            if self.cancel_requested() {
                self.slots[index].ensure(item.key, || Err("已取消载入，可重试".to_string()));
                continue;
            }
            let photo_id = item.key.photo_id.clone();
            let other_bytes = self.slots[1 - index].rgba.as_ref().map_or(0, |rgba| rgba.len() as u64);
            let remaining = pickpick_rules::BudgetLimits::current().visible_bytes.saturating_sub(other_bytes);
            let loaded = self.load_verified(&item.photo, item.source).and_then(|image| {
                if image.rgba.len() as u64 > remaining {
                    Err("可见图像合计超出 1024 MiB，无法显示此侧".to_string())
                } else { Ok(image) }
            });
            if self.cancel_requested() {
                self.slots[index].ensure(item.key, || Err("已取消载入，可重试".to_string()));
                return;
            }
            self.slots[index].ensure(item.key, || loaded);
            if self.slots[index].rgba.is_some() {
                self.image_blocked.remove(&photo_id);
            } else {
                self.image_blocked.insert(photo_id);
            }
        }
        self.apply_saved_rotation();
    }

    fn visible_photos(&self) -> Vec<PhotoAsset> {
        let ids = if self.route == AppRoute::Preview {
            self.viewer.photo_id.clone().into_iter().collect::<Vec<_>>()
        } else {
            self.head_ids()
        };
        ids.iter().filter_map(|id| self.photo(id).cloned()).collect()
    }

    fn reject_changed_source(&mut self, photo: &PhotoAsset, source: DisplaySource) -> bool {
        if photo.sample.is_some() || self.imported.is_none() {
            return false;
        }
        let file = source_file(photo, source);
        let Some(file) = file else {
            return false;
        };
        if let Err(message) = self.source_matches(photo, file) {
            self.fail_analysis(format!("输入已变化：{message}"));
            return true;
        }
        false
    }

    fn apply_saved_rotation(&mut self) {
        let key = if self.route == AppRoute::Review && self.is_comparing() {
            self.selected_group.clone()
        } else {
            self.canvas_photo_id()
        };
        self.canvas.rotation_degrees = key.as_deref().map(|id| self.rotation_degrees(id)).unwrap_or(0);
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
        let visible = if self.route == AppRoute::Review && self.is_comparing() { 2 } else { 1 };
        for (index, id) in ids.iter().take(visible).enumerate() {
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
                    library_id: photo.library_id.clone(),
                    content_version: source_file(&photo, source).map(|file| file.content_version).unwrap_or(0),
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

fn credential_targets(
    manifest: &LibraryManifest,
    imported: &ImportedFolder,
    selected: &BTreeSet<String>,
    reviews: &ReviewBook,
    blocked: &BTreeSet<String>,
) -> Result<Vec<pickpick_platform::ProtectTarget>, String> {
    if selected.is_empty() {
        return Err("没有勾选要移入的照片".to_string());
    }
    if selected.iter().any(|id| manifest.photos.iter().all(|photo| &photo.id != id)) {
        return Err("勾选的照片不在当前清单，未移动".to_string());
    }
    let mut targets = Vec::new();
    let mut names = BTreeSet::new();
    let mut identities = BTreeSet::new();
    for photo in &manifest.photos {
        if !selected.contains(&photo.id) {
            continue;
        }
        let state = reviews.photo(&photo.id);
        if state.disposition != Disposition::Deleted {
            return Err(format!("{} 的删除标记已取消，请重新核对", photo.display_name));
        }
        if state.liked {
            return Err(format!("{} 同时标记了喜欢，整批未移动", photo.display_name));
        }
        if blocked.contains(&photo.id) {
            return Err(format!("{} 的图像尚未重新复核，整批未移动", photo.display_name));
        }
        if photo.files.is_empty() {
            return Err(format!("{} 没有可追踪的文件，整批未移动", photo.display_name));
        }
        for file in &photo.files {
            if !direct_child(&file.relative_name) {
                return Err(format!("{}：不是根目录的直接子项，整批未移动", file.relative_name));
            }
            if !names.insert(file.relative_name.clone()) {
                return Err(format!("{}：清单里有重复文件，整批未移动", file.relative_name));
            }
            let tracked = imported
                .sources
                .iter()
                .find(|source| source.photo_id == photo.id && source.relative_name == file.relative_name)
                .ok_or_else(|| format!("{}：缺少完整追踪，未用缩短的文件号补齐", file.relative_name))?;
            if tracked.number_of_links != 1 {
                return Err(format!("{}：是硬链接，整批未移动", file.relative_name));
            }
            if file.content_version != tracked.content_version
                || file.version.device != tracked.identity.volume_serial
                || file.version.inode != tracked.identity.low_inode()
                || file.version.byte_size != tracked.byte_size
                || file.version.modified != tracked.modified
                || file.version.changed != tracked.changed
            {
                return Err(format!("{}：显示来源的文件版本已变化，整批未移动", file.relative_name));
            }
            let expected = [
                join_root(&imported.root.display_path, &file.relative_name),
                join_root(&imported.root.open_path, &file.relative_name),
            ];
            if !expected.iter().any(|path| same_path(path, &file.path)) {
                return Err(format!("{}：路径与导入根目录不一致，整批未移动", file.relative_name));
            }
            if !identities.insert((tracked.identity.volume_serial, tracked.identity.file_id)) {
                return Err(format!("{}：文件身份重复，整批未移动", file.relative_name));
            }
            targets.push(pickpick_platform::ProtectTarget {
                photo_id: photo.id.clone(),
                display_name: photo.display_name.clone(),
                relative_name: file.relative_name.clone(),
                original_path: file.path.clone(),
                identity: tracked.identity,
                byte_size: tracked.byte_size,
                modified: tracked.modified,
                changed: tracked.changed,
                content_version: tracked.content_version,
            });
        }
    }
    if targets.is_empty() {
        return Err("没有可移动的文件".to_string());
    }
    Ok(targets)
}

fn same_targets(left: &[pickpick_platform::ProtectTarget], right: &[pickpick_platform::ProtectTarget]) -> bool {
    left == right
}

fn disk_matches_targets(imported: &ImportedFolder, targets: &[pickpick_platform::ProtectTarget]) -> Result<(), String> {
    for target in targets {
        let observed = pickpick_platform::probe_trash_child(&imported.root, &target.relative_name)
            .map_err(|error| format!("{}：无法读取磁盘（{}），请重新核对", target.relative_name, error.message))?;
        if !observed.exists || observed.is_reparse || !observed.is_regular_file || observed.number_of_links != 1 {
            return Err(format!("{}：磁盘上不是单链接普通文件，请重新核对", target.relative_name));
        }
        if observed.identity != target.identity
            || observed.byte_size != target.byte_size
            || observed.modified != target.modified
            || observed.changed != target.changed
            || observed.parent.volume_serial != imported.root.volume_serial
            || observed.parent.file_id != imported.root.file_id
        {
            return Err(format!("{}：磁盘版本与冻结目标不一致，请重新核对", target.relative_name));
        }
    }
    Ok(())
}

fn protect_line(file: &pickpick_platform::ProtectFileReport) -> String {
    format!(
        "{} 阶段 {} 大小 {} 原路径 {} 暂存 {} 回收副本 {} {}",
        file.relative_name,
        file.stage,
        file.byte_size,
        file.original_path,
        if file.staged_path.is_empty() { "无" } else { file.staged_path.as_str() },
        if file.recycle_parsing.is_empty() { "无" } else { file.recycle_parsing.as_str() },
        file.note
    )
}

fn hidden_side(photo: &PhotoAsset, source: DisplaySource) -> Option<String> {
    let shown = effective_source(photo, source);
    let names = photo
        .files
        .iter()
        .filter(|file| {
            let kind = if file.kind == pickpick_core::FileKind::Raw {
                DisplaySource::Raw
            } else {
                DisplaySource::Jpeg
            };
            kind != shown
        })
        .map(|file| file.relative_name.clone())
        .collect::<Vec<_>>();
    if names.is_empty() {
        None
    } else {
        Some(names.join("、"))
    }
}

fn direct_child(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && !name.contains(['\\', '/', ':'])
}

fn join_root(root: &str, relative: &str) -> String {
    format!("{}\\{relative}", root.trim_end_matches(['\\', '/']))
}

fn same_path(left: &str, right: &str) -> bool {
    left.replace('/', "\\").trim_end_matches('\\').eq_ignore_ascii_case(right.replace('/', "\\").trim_end_matches('\\'))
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

fn note_undecodable_stills(manifest: &mut LibraryManifest, mut progress: impl FnMut(usize, usize) -> bool) {
    let mut notes = Vec::new();
    let total = manifest.photos.iter().flat_map(|photo| &photo.files)
        .filter(|file| file.kind == pickpick_core::FileKind::Other).count();
    let mut done = 0;
    for photo in &manifest.photos {
        for file in &photo.files {
            if file.kind != pickpick_core::FileKind::Other { continue; }
            if !progress(done, total) { return; }
            done += 1;
            let extension = file.relative_name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
            if file.version.byte_size > 8 * 1024 * 1024 {
                notes.push((file.relative_name.clone(), format!("导入时未解码 {extension}")));
                continue;
            }
            if let Err(message) = crate::canvas::check_decode_budget(file) {
                notes.push((file.relative_name.clone(), message));
                continue;
            }
            match fs::read(&file.path) {
                Ok(bytes) => {
                    if let Err(message) = decode_still_bytes(&bytes) {
                        notes.push((file.relative_name.clone(), format!("{extension}：{message}")));
                    }
                }
                Err(_) => notes.push((file.relative_name.clone(), format!("无法读取 {extension}"))),
            }
        }
    }
    if total > 0 && !progress(done, total) { return; }
    for (name, reason) in notes {
        manifest.warnings.push(pickpick_core::ScanWarning { name, reason });
    }
}

fn snapshot_all_failed(snapshot: &GroupingSnapshot) -> bool {
    let mut any = false;
    for day in &snapshot.days {
        if day.ordered_ids.is_empty() {
            continue;
        }
        any = true;
        if day.failures.len() != day.ordered_ids.len() {
            return false;
        }
    }
    any
}

fn all_failed_message(snapshot: &GroupingSnapshot, manifest: &LibraryManifest) -> String {
    let names = manifest.photos.iter().map(|photo| (photo.id.as_str(), photo.files.first().map_or(photo.display_name.as_str(), |file| file.relative_name.as_str()))).collect::<std::collections::HashMap<_, _>>();
    let mut reasons = Vec::new();
    for day in &snapshot.days {
        for failure in &day.failures {
            let name = names.get(failure.photo_id.as_str()).copied().unwrap_or("未知照片");
            reasons.push(format!("{} · {}", name, failure.reason));
        }
    }
    if reasons.is_empty() {
        "全部照片分析失败".to_string()
    } else {
        format!("全部 {} 张照片分析失败\n{}", reasons.len(), reasons.join("\n"))
    }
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
        let raw_failure = shell.slots[0].failure.clone().unwrap_or_default();
        assert!(raw_failure.starts_with(crate::copy::RAW_DEVELOP_FAILED), "{raw_failure}");
        assert!(!raw_failure.contains("内嵌"));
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
