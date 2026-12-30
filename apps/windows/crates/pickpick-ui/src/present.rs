// version: 1.0
// author: wilbur
// decription: 把会话画成矩形、文字和画布指令

//! 布局用 DIP。直方图用画布显示区域的左上角加 12，不跟窗口左上角，也不跟放大后的图像。

use pickpick_core::{AppRoute, GroupKind, GroupingSource};
use pickpick_rules::{
    library_content_width, library_sidebar_width, normal_card_columns, normal_card_height, normal_card_sample_ids, normal_card_cell_widths, similar_card_width,
    similar_collage_height, similar_grid_gap, similar_three_right_column_width,
};

use crate::canvas::{histogram_box, histogram_origin, placed_size, DisplaySource};
use crate::copy::{self, grouping_note};
use crate::pages::{self, PickPart, Surface};
use crate::session::{ControlId, GroupViewport, Shell, TrashPhase};
use crate::session::thumbnail::{Thumbnail, ThumbnailKey};
use crate::theme::{Metrics, Srgb, ACCENT, BACKGROUND, CANVAS, DELETE_TEXT, DIVIDER, KEEP, LIKE, SECONDARY, SELECTED, SURFACE, TEXT};

#[derive(Clone, Debug, PartialEq)]
pub struct RectCmd {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub color: Srgb,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TextCmd {
    pub x: f64,
    pub y: f64,
    pub text: String,
    pub size: f32,
    pub color: Srgb,
    pub max_width: Option<f64>,
    pub centered: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct HitCmd {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub id: ControlId,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IconKind {
    Brand,
}

#[derive(Clone, Debug, PartialEq)]
pub struct IconCmd {
    pub kind: IconKind,
    pub x: f64,
    pub y: f64,
    pub size: f64,
    pub color: Srgb,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ButtonStyle {
    Quiet,
    Standard,
    Primary,
    Selected,
    Danger,
    Destructive,
    Disabled,
    Checkbox { checked: bool, locked: bool },
    Card,
    DropZone,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ButtonCmd {
    pub hit: HitCmd,
    pub style: ButtonStyle,
    pub hovered: bool,
    pub pressed: bool,
}

#[derive(Clone, Debug)]
pub struct PhotoCmd {
    pub slot: usize,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub rotation: i32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct HistogramCmd {
    pub x: f64,
    pub y: f64,
    pub red: [f32; 256],
    pub green: [f32; 256],
    pub blue: [f32; 256],
}

#[derive(Clone, Debug, PartialEq)]
pub struct ThumbnailCmd {
    pub key: ThumbnailKey,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub selected: bool,
    pub sparse: bool,
    pub overlay: bool,
    pub value: Option<Thumbnail>,
}

#[derive(Clone, Debug)]
pub struct DisplayList {
    pub rects: Vec<RectCmd>,
    pub buttons: Vec<ButtonCmd>,
    pub overlay_buttons: Vec<ButtonCmd>,
    pub sheet_buttons: Vec<ButtonCmd>,
    pub scroll_limit: usize,
    pub texts: Vec<TextCmd>,
    pub hits: Vec<HitCmd>,
    pub icons: Vec<IconCmd>,
    pub photos: Vec<PhotoCmd>,
    pub histograms: Vec<HistogramCmd>,
    pub holes: Vec<RectCmd>,
    pub overlay_rects: Vec<RectCmd>,
    pub overlay_texts: Vec<TextCmd>,
    pub overlay_hits: Vec<HitCmd>,
    pub sheet_rects: Vec<RectCmd>,
    pub sheet_texts: Vec<TextCmd>,
    pub sheet_hits: Vec<HitCmd>,
    pub review_thumb: Option<ReviewThumbCmd>,
    pub thumbnails: Vec<ThumbnailCmd>,
    pub modal: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ReviewThumbCmd {
    pub photo_id: String,
    pub failure: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub source_width: u32,
    pub source_height: u32,
    pub rgba: Vec<u8>,
}

impl DisplayList {
    pub fn same_overlay(&self, other: &Self) -> bool {
        self.rects == other.rects && self.holes == other.holes
            && self.buttons == other.buttons && self.overlay_buttons == other.overlay_buttons && self.sheet_buttons == other.sheet_buttons
            && self.histograms == other.histograms && self.icons == other.icons && self.texts == other.texts
            && self.overlay_rects == other.overlay_rects && self.overlay_texts == other.overlay_texts
            && self.sheet_rects == other.sheet_rects && self.sheet_texts == other.sheet_texts
            && self.review_thumb == other.review_thumb && self.thumbnails == other.thumbnails
    }

    pub fn active_hits(&self) -> &[HitCmd] {
        if !self.sheet_hits.is_empty() {
            &self.sheet_hits
        } else if self.modal {
            &self.overlay_hits
        } else {
            &self.hits
        }
    }
}

struct Pen<'a> {
    shell: &'a Shell,
    metrics: Metrics,
    list: DisplayList,
    overlay: bool,
    sheet: bool,
}

pub fn present(shell: &Shell, width: f64, height: f64) -> DisplayList {
    let metrics = Metrics::new(width, height);
    let mut pen = Pen {
        shell,
        metrics,
        list: DisplayList {
            rects: Vec::new(),
            buttons: Vec::new(),
            overlay_buttons: Vec::new(),
            sheet_buttons: Vec::new(),
            scroll_limit: 0,
            texts: Vec::new(),
            hits: Vec::new(),
            icons: Vec::new(),
            photos: Vec::new(),
            histograms: Vec::new(),
            holes: Vec::new(),
            overlay_rects: Vec::new(),
            overlay_texts: Vec::new(),
            overlay_hits: Vec::new(),
            sheet_rects: Vec::new(),
            sheet_texts: Vec::new(),
            sheet_hits: Vec::new(),
            review_thumb: None,
            thumbnails: Vec::new(),
            modal: false,
        },
        overlay: false,
        sheet: false,
    };
    pen.fill(0.0, 0.0, width, height, BACKGROUND);
    if let Some(progress) = &shell.import_progress {
        pen.import_panel(progress);
        return pen.list;
    }
    let surfaces = pages::visible(shell);
    for (index, surface) in surfaces.iter().copied().enumerate() {
        pen.overlay = index > 0;
        if pen.overlay {
            // The modal may cut through a background label at either edge of the panel.
            pen.fill(0.0, 0.0, width, height, Srgb::rgb(0xDDE2E9));
        }
        match surface {
            Surface::Home => pen.home(),
            Surface::OpenMode => pen.open_mode(),
            Surface::Analysis => pen.analysis(),
            Surface::Preview => pen.preview(),
            Surface::DateGroups => pen.groups(),
            Surface::Pick(part) if pages::is_pick(surface) => pen.pick(part),
            Surface::Pick(_) => {}
            Surface::Trash(phase) => pen.trash(phase),
            Surface::Recovery => pen.recovery(),
        }
    }
    if shell.full_text.is_some() || shell.review.is_some() {
        pen.overlay = false;
        pen.sheet = true;
        pen.fill(0.0, 0.0, width, height, Srgb::rgb(0xDDE2E9));
        pen.fill(24.0, 16.0, width - 48.0, height - 32.0, SURFACE);
        pen.list.scroll_limit = 0;
        let mut text_top = 72.0;
        if let Some(review) = &shell.review {
            let title = if review.failure.is_empty() {
                format!("复核 {} · 已解码 {}×{}", shell.display_name(&review.photo_id), review.width, review.height)
            } else {
                format!("复核 {} 失败：{}", shell.display_name(&review.photo_id), review.failure)
            };
            pen.bounded_text(48.0, 28.0, title, 16.0, TEXT, Some(width - 96.0));
            if !review.rgba.is_empty() && review.width > 0 && review.height > 0 {
                let fitted = fit_thumb(review.width, review.height, 220.0, 140.0);
                pen.list.review_thumb = Some(ReviewThumbCmd {
                    photo_id: review.photo_id.clone(),
                    failure: review.failure.clone(),
                    x: 48.0,
                    y: 56.0,
                    width: fitted.0,
                    height: fitted.1,
                    source_width: review.width,
                    source_height: review.height,
                    rgba: review.rgba.clone(),
                });
                text_top = 64.0 + fitted.1 + 12.0;
            }
        } else {
            pen.text(48.0, 28.0, "全文", 20.0, TEXT);
        }
        let lines = vec![shell.full_text.clone().unwrap_or_default()];
        pen.scroll_lines(48.0, text_top, width - 96.0, height - 120.0, shell.full_offset, &lines);
        pen.button(48.0, height - 72.0, 88.0, copy::CLOSE, ControlId::CancelDialog, false);
        pen.button(148.0, height - 72.0, 72.0, "上", ControlId::TrashScroll(-1), false);
        pen.button(228.0, height - 72.0, 72.0, "下", ControlId::TrashScroll(1), false);
        if let Some(notice) = &shell.notice {
            pen.bounded_text(320.0, height - 64.0, notice.clone(), 14.0, DELETE_TEXT, Some(width - 348.0));
        }
    } else {
        pen.sheet = false;
        pen.overlay = shell.dialog.is_some();
        if let Some(notice) = &shell.notice {
            if shell.dialog.is_none() && matches!(shell.route, AppRoute::Preview | AppRoute::Groups | AppRoute::Review) {
                // Header notices share the library title slot, never the bottom action row.
                if shell.route == AppRoute::Review {
                    // The review header owns the notice beneath its title.
                } else {
                    pen.bounded_text(120.0, 30.0, notice.clone(), 14.0, DELETE_TEXT, Some(width - 492.0));
                }
            } else if shell.dialog.is_none() && shell.route == AppRoute::Home {
                pen.center_text(28.0, height - 78.0, width - 56.0, notice.clone(), 14.0, SECONDARY);
            } else {
                pen.bounded_text(28.0, height - 28.0, notice.clone(), 14.0, DELETE_TEXT, Some(width - 56.0));
            }
        }
    }
    pen.list.modal = shell.busy || shell.dialog.is_some() || shell.full_text.is_some() || shell.review.is_some();
    pen.list
}

fn fit_thumb(width: u32, height: u32, max_w: f64, max_h: f64) -> (f64, f64) {
    let width = f64::from(width).max(1.0);
    let height = f64::from(height).max(1.0);
    let scale = (max_w / width).min(max_h / height).min(1.0);
    (width * scale, height * scale)
}

fn wrap_lines(lines: &[String], width: f64) -> Vec<String> {
    let columns = (width.floor() as usize).max(16);
    let mut wrapped = Vec::new();
    for line in lines.iter().flat_map(|line| line.split('\n')) {
        let line = line.strip_suffix('\r').unwrap_or(line);
        let mut row = String::new();
        let mut used = 0usize;
        if line.is_empty() {
            wrapped.push(String::new());
            continue;
        }
        let mut chars = line.chars().peekable();
        while let Some(ch) = chars.next() {
            // Conservative logical-pixel advances for the 14 DIP body face.
            let units = match ch {
                'M' | 'W' | 'm' | 'w' | '@' | '%' | '&' => 16,
                'A'..='Z' => 10,
                ch if ch.is_ascii() => 8,
                _ => 16,
            };
            let trailing = if chars.peek().is_some_and(|next| "，。；：！？、）】》".contains(*next)) { 16 } else { 0 };
            if used > 0 && used + units + trailing > columns {
                wrapped.push(std::mem::take(&mut row));
                used = 0;
            }
            row.push(ch);
            used += units;
        }
        if !row.is_empty() {
            wrapped.push(row);
        }
    }
    wrapped
}

impl Pen<'_> {
    fn fill(&mut self, x: f64, y: f64, width: f64, height: f64, color: Srgb) {
        let rect = RectCmd { x, y, width, height, color };
        if self.sheet {
            self.list.sheet_rects.push(rect);
        } else if self.overlay {
            self.list.overlay_rects.push(rect);
        } else {
            self.list.rects.push(rect);
        }
    }

    fn text(&mut self, x: f64, y: f64, text: impl Into<String>, size: f32, color: Srgb) {
        self.bounded_text(x, y, text, size, color, None);
    }

    fn bounded_text(&mut self, x: f64, y: f64, text: impl Into<String>, size: f32, color: Srgb, max_width: Option<f64>) {
        let text = TextCmd {
            x,
            y,
            text: text.into(),
            size,
            color,
            max_width,
            centered: false,
        };
        if self.sheet {
            self.list.sheet_texts.push(text);
        } else if self.overlay {
            self.list.overlay_texts.push(text);
        } else {
            self.list.texts.push(text);
        }
    }

    fn push_hit(&mut self, hit: HitCmd) {
        if self.sheet {
            self.list.sheet_hits.push(hit);
        } else if self.overlay {
            self.list.overlay_hits.push(hit);
        } else {
            self.list.hits.push(hit);
        }
    }

    fn button(&mut self, x: f64, y: f64, width: f64, label: &str, id: ControlId, prominent: bool) {
        let style = match &id {
            ControlId::Back | ControlId::Help | ControlId::Undo => ButtonStyle::Quiet,
            ControlId::SwitchPreview | ControlId::SwitchPick if prominent => ButtonStyle::Selected,
            ControlId::TrashExecute(_) => ButtonStyle::Destructive,
            ControlId::Decide(pickpick_rules::ReviewKeyDecision::Delete | pickpick_rules::ReviewKeyDecision::DeleteBoth) => ButtonStyle::Danger,
            _ if prominent => ButtonStyle::Primary,
            _ => ButtonStyle::Standard,
        };
        self.styled_button(x, y, width, label, id, style);
    }

    fn styled_button(&mut self, x: f64, y: f64, width: f64, label: &str, id: ControlId, style: ButtonStyle) {
        let hit = HitCmd { x, y, width, height: 36.0, id };
        if style != ButtonStyle::Disabled {
            self.push_hit(hit.clone());
        }
        let command = ButtonCmd { hit, style, hovered: false, pressed: false };
        let (buttons, texts) = if self.sheet {
            (&mut self.list.sheet_buttons, &mut self.list.sheet_texts)
        } else if self.overlay {
            (&mut self.list.overlay_buttons, &mut self.list.overlay_texts)
        } else {
            (&mut self.list.buttons, &mut self.list.texts)
        };
        buttons.push(command);
        let color = match style {
            ButtonStyle::Primary | ButtonStyle::Destructive => SURFACE,
            ButtonStyle::Selected => ACCENT,
            ButtonStyle::Danger => DELETE_TEXT,
            ButtonStyle::Disabled => SECONDARY,
            _ => TEXT,
        };
        texts.push(TextCmd { x: x + 8.0, y: y + 8.0, text: label.to_string(), size: 16.0, color, max_width: Some(width - 16.0), centered: true });
    }

    fn card(&mut self, x: f64, y: f64, width: f64, height: f64, id: ControlId, style: ButtonStyle) {
        let hit = HitCmd { x, y, width, height, id };
        if !matches!(style, ButtonStyle::Disabled | ButtonStyle::Checkbox { locked: true, .. }) { self.push_hit(hit.clone()); }
        let buttons = if self.overlay { &mut self.list.overlay_buttons } else { &mut self.list.buttons };
        buttons.push(ButtonCmd { hit, style, hovered: false, pressed: false });
    }

    fn center_text(&mut self, x: f64, y: f64, width: f64, text: impl Into<String>, size: f32, color: Srgb) {
        self.bounded_text(x, y, text, size, color, Some(width));
        let texts = if self.overlay { &mut self.list.overlay_texts } else { &mut self.list.texts };
        if let Some(text) = texts.last_mut() { text.centered = true; }
    }

    fn progress_bar(&mut self, x: f64, y: f64, width: f64, fraction: f64) {
        self.fill(x, y, width, 5.0, DIVIDER);
        if fraction > 0.0 { self.fill(x, y, width * fraction.clamp(0.0, 1.0), 5.0, ACCENT); }
    }

    fn thumbnail(&mut self, photo_id: &str, x: f64, y: f64, width: f64, height: f64, selected: bool) {
        self.thumbnail_with_fill(photo_id, x, y, width, height, selected, false);
    }

    fn thumbnail_with_fill(&mut self, photo_id: &str, x: f64, y: f64, width: f64, height: f64, selected: bool, sparse: bool) {
        let Some(key) = self.shell.thumbnail_key(photo_id) else { return; };
        let value = self.shell.thumbnail(&key).cloned();
        self.fill(x, y, width, height, if selected { ACCENT } else { CANVAS });
        if selected && !matches!(value, Some(Ok(_))) {
            self.fill(x + 2.0, y + 2.0, width - 4.0, height - 4.0, CANVAS);
        }
        self.list.thumbnails.push(ThumbnailCmd { key: key.clone(), x: x + 2.0, y: y + 2.0, width: width - 4.0, height: height - 4.0, selected, sparse, overlay: self.overlay, value: value.clone() });
        match value {
            None => self.bounded_text(x + 4.0, y + 4.0, "载入…", 12.0, TEXT, Some(width - 8.0)),
            Some(Err(reason)) => {
                self.bounded_text(x + 4.0, y + 2.0, reason, 12.0, DELETE_TEXT, Some(width - 8.0));
                self.bounded_text(x + 4.0, y + height - 18.0, "重试", 12.0, TEXT, Some(width - 8.0));
                self.push_hit(HitCmd { x, y: y + height - 18.0, width, height: 18.0, id: ControlId::RetryThumbnail(key) });
            }
            Some(Ok(_)) => {}
        }
    }

    fn import_panel(&mut self, progress: &crate::session::ImportProgress) {
        self.overlay = true;
        self.list.modal = true;
        let (width, height) = (self.metrics.width, self.metrics.height);
        let (x, y) = ((width - 420.0) / 2.0, (height - 248.0) / 2.0);
        self.fill(0.0, 0.0, width, height, Srgb::rgb(0xDDE2E9));
        self.fill(x, y, 420.0, 248.0, SURFACE);
        self.center_text(x + 28.0, y + 26.0, 364.0, progress.stage, 20.0, TEXT);
        self.center_text(x + 28.0, y + 60.0, 364.0, &progress.folder, 14.0, SECONDARY);
        let done = progress.done;
        if let Some(total) = progress.total.filter(|total| *total > 0) {
            let fraction = done as f64 / total as f64;
            self.progress_bar(x + 28.0, y + 103.0, 364.0, fraction);
            self.text(x + 28.0, y + 120.0, format!("{done} / {total} 个文件"), 14.0, TEXT);
            self.center_text(x + 332.0, y + 120.0, 60.0, format!("{}%", done * 100 / total), 14.0, ACCENT);
        } else {
            self.center_text(x + 28.0, y + 106.0, 364.0, format!("已读取 {done} 项"), 16.0, TEXT);
        }
        let seconds = progress.started.elapsed().as_secs_f64();
        self.center_text(x + 28.0, y + 151.0, 364.0, format!("已用时 {seconds:.1} 秒 · 可按 Esc 取消"), 14.0, SECONDARY);
        self.button(x + 156.0, y + 186.0, 108.0, "取消", ControlId::CancelDialog, false);
    }

    fn home(&mut self) {
        let width = self.metrics.width;
        let height = self.metrics.height;
        let header = if self.metrics.short() { 54.0 } else { 64.0 };
        self.fill(0.0, 0.0, width, header, SURFACE);
        self.list.icons.push(IconCmd { kind: IconKind::Brand, x: 20.0, y: (header - 36.0) / 2.0, size: 36.0, color: ACCENT });
        self.text(60.0, (header - 28.0) / 2.0, copy::APP_NAME, 22.0, TEXT);
        if let Some(manifest) = &self.shell.manifest {
            self.button(width - 430.0, 12.0, 300.0, &copy::resume_title(&manifest.name), ControlId::ResumeLibrary, false);
        }
        self.button(width - 120.0, 12.0, 92.0, copy::SHORTCUTS, ControlId::Help, false);
        let zone_w = (width - 60.0).min(940.0);
        let zone_x = (width - zone_w) / 2.0;
        let zone_h = if self.metrics.short() { 320.0 } else { (height * 0.465).clamp(360.0, 450.0) };
        let zone_y = (height - zone_h) / 2.0;
        self.card(zone_x, zone_y, zone_w, zone_h, ControlId::OpenFolder, ButtonStyle::DropZone);
        let art = if self.metrics.short() { 96.0 } else { 128.0 };
        let art_y = zone_y + (zone_h - art - 148.0) / 2.0;
        self.list.icons.push(IconCmd { kind: IconKind::Brand, x: (width - art) / 2.0, y: art_y, size: art, color: ACCENT });
        let title_y = art_y + art + 14.0;
        self.center_text(zone_x, title_y, zone_w, copy::DROP_TITLE, 26.0, TEXT);
        self.center_text(zone_x, title_y + 40.0, zone_w, copy::DROP_DETAIL, 14.0, SECONDARY);
        self.button(width / 2.0 - 125.0, title_y + 78.0, 250.0, &format!("{}   Ctrl+O", copy::CHOOSE_FOLDER), ControlId::OpenFolder, true);
        self.text(28.0, height - 36.0, copy::SAFETY_CONFIRMED, 14.0, SECONDARY);
        self.text(width - 146.0, height - 36.0, copy::version(), 14.0, SECONDARY);
    }

    fn open_mode(&mut self) {
        let manifest = self.shell.candidate.as_ref().or(self.shell.manifest.as_ref());
        let warnings = manifest.map(|m| m.warnings.as_slice()).unwrap_or_default();
        let panel_w = 474.0;
        let panel_h = if warnings.is_empty() { 380.0 } else { 548.0 };
        let x = (self.metrics.width - panel_w) / 2.0;
        let y = (self.metrics.height - panel_h) / 2.0;
        let inner = panel_w - 48.0;
        self.fill(x, y, panel_w, panel_h, SURFACE);
        self.text(x + 24.0, y + 22.0, copy::MODE_TITLE, 22.0, TEXT);
        self.button(x + panel_w - 94.0, y + 18.0, 70.0, copy::CLOSE, ControlId::CancelDialog, false);
        if let Some(manifest) = manifest {
            self.bounded_text(x + 24.0, y + 66.0, manifest.name.clone(), 14.0, SECONDARY, Some(inner - 120.0));
            self.text(x + panel_w - 142.0, y + 66.0, copy::photo_count(manifest.photos.len()), 14.0, SECONDARY);
            if manifest.is_sample() { self.text(x + 24.0, y + 88.0, copy::SAMPLE_GROUPING, 14.0, ACCENT); }
        }
        let mut top = y + 116.0;
        if !warnings.is_empty() {
            self.fill(x + 24.0, top, inner, 148.0, BACKGROUND);
            self.text(x + 36.0, top + 9.0, format!("{} 项导入警告 · 滚动查看", warnings.len()), 14.0, DELETE_TEXT);
            let lines = warnings.iter().map(|warning| format!("{}  ·  {}", warning.name, warning.reason)).collect::<Vec<_>>();
            self.scroll_lines(x + 36.0, top + 34.0, inner - 24.0, top + 140.0, self.shell.mode_offset, &lines);
            top += 168.0;
        }
        for (index, (symbol, title, detail, id)) in [("◉", copy::PREVIEW_TITLE, copy::PREVIEW_DETAIL, ControlId::ChoosePreview), ("✓", copy::PICK_TITLE, copy::PICK_DETAIL, ControlId::ChoosePick)].into_iter().enumerate() {
            let row_y = top + index as f64 * 90.0;
            self.card(x + 24.0, row_y, inner, 78.0, id, if self.shell.busy { ButtonStyle::Disabled } else { ButtonStyle::Card });
            self.text(x + 42.0, row_y + 14.0, symbol, 28.0, ACCENT);
            self.text(x + 92.0, row_y + 12.0, title, 18.0, TEXT);
            for (line, text) in wrap_lines(&[detail.to_string()], inner - 82.0).into_iter().take(2).enumerate() {
                self.bounded_text(x + 92.0, row_y + 36.0 + line as f64 * 19.0, text, 14.0, SECONDARY, Some(inner - 82.0));
            }
        }
        self.bounded_text(x + 24.0, y + panel_h - 48.0, copy::MODE_NOTE, 14.0, SECONDARY, Some(inner));
    }

    fn analysis(&mut self) {
        let width = 600.0_f64.min(self.metrics.width - 80.0);
        let x = (self.metrics.width - width) / 2.0;
        let y = (self.metrics.height - 450.0) / 2.0;
        if let Some(failure) = &self.shell.failure {
            let title = if self.shell.stale_notice().is_some() { "图库已暂停，等待磁盘核对" } else { copy::ANALYSIS_FAILED };
            self.center_text(x, y + 20.0, width, title, 24.0, DELETE_TEXT);
            if let Some(manifest) = &self.shell.manifest { self.center_text(x, y + 62.0, width, manifest.name.clone(), 14.0, SECONDARY); }
            self.fill(x, y + 96.0, width, 190.0, SURFACE);
            self.scroll_lines(x + 16.0, y + 112.0, width - 32.0, y + 272.0, 0, std::slice::from_ref(&failure.message));
            self.button(x, y + 302.0, 110.0, "查看详情", ControlId::TrashShowFull(failure.message.clone()), false);
            if self.shell.stale_notice().is_none() { self.button(x, y + 356.0, 96.0, copy::BACK, ControlId::Back, false); }
            if failure.input_changed { self.button(x + 120.0, y + 356.0, 120.0, copy::REIMPORT, ControlId::Reimport, false); }
            if self.shell.can_reconcile() {
                self.button(x + width - 148.0, y + 356.0, 148.0, "重新核对磁盘", ControlId::ReconcileLibrary, true);
            } else if self.shell.stale_notice().is_none() {
                self.button(x + width - 96.0, y + 356.0, 96.0, copy::RETRY, ControlId::RetryAnalysis, true);
            }
            return;
        }
        self.center_text(x, y + 20.0, width, copy::ANALYSIS_TITLE, 24.0, TEXT);
        let total = self.shell.manifest.as_ref().map_or(0, |manifest| manifest.photos.len());
        if let Some(manifest) = &self.shell.manifest { self.center_text(x, y + 64.0, width, format!("{} · {}", manifest.name, copy::photo_count(total)), 14.0, SECONDARY); }
        self.text(x, y + 120.0, format!("已提取特征  {} / {total}", self.shell.analysis_photos), 16.0, TEXT);
        self.progress_bar(x, y + 150.0, width, self.shell.analysis_photos as f64 / total.max(1) as f64);
        self.text(x, y + 190.0, format!("比较相似照片  {} / {}", self.shell.analysis_compared, self.shell.analysis_pairs), 16.0, TEXT);
        if self.shell.analysis_pairs > 0 { self.progress_bar(x, y + 220.0, width, self.shell.analysis_compared as f64 / self.shell.analysis_pairs as f64); }
        self.text(x, y + 250.0, format!("已处理日期 {} · 本阶段已用 {} 秒", self.shell.analysis_days, self.shell.analysis_elapsed()), 14.0, SECONDARY);
        self.button(x + width / 2.0 - 60.0, y + 310.0, 120.0, copy::CANCEL_ANALYSIS, ControlId::CancelAnalysis, false);
    }

    fn preview(&mut self) {
        self.chrome(true);
        let canvas = self.canvas_rect(1);
        let ids = self.shell.shown_preview_ids();
        let index = self.shell.viewer.index.unwrap_or(0);
        let liked = self.shell.reviews.counts(&self.shell.preview_order()).liked;
        let y = self.metrics.height - 52.0;
        let filter = if self.shell.viewer.favorites_only { ButtonStyle::Selected } else { ButtonStyle::Standard };
        self.styled_button(self.metrics.width - 164.0, y, 140.0, &format!("只看喜欢 {liked}"), ControlId::ToggleFavorites, filter);
        if ids.is_empty() {
            self.fill(canvas.0, canvas.1, canvas.2, canvas.3, CANVAS);
            self.center_text(canvas.0, canvas.1 + canvas.3 / 2.0 - 34.0, canvas.2, copy::FAVORITES_EMPTY, 20.0, TEXT);
            self.button(self.metrics.width / 2.0 - 70.0, canvas.1 + canvas.3 / 2.0 + 6.0, 140.0, copy::SHOW_ALL, ControlId::ShowAllPhotos, false);
            return;
        }
        self.draw_canvas(canvas, 0, false);
        self.bounded_text(canvas.0 + canvas.2 - 150.0, canvas.1 + canvas.3 + 2.0, format!("{} / {}", index + 1, ids.len()), 14.0, TEXT, Some(134.0));
        let (thumb_w, thumb_h) = if self.metrics.short() { (70.0, 48.0) } else { (80.0, 58.0) };
        let cell = thumb_w + 6.0;
        let count = ((canvas.2 / cell).floor() as usize).max(1).min(ids.len());
        let first = index.min(ids.len()-1).saturating_sub(count / 2).min(ids.len() - count);
        let strip_x = (self.metrics.width - (count as f64 * cell - 6.0)) / 2.0;
        for (offset, id) in ids.iter().skip(first).take(count).enumerate() {
            let x = strip_x + offset as f64 * cell;
            let thumb_y = self.metrics.height - 132.0;
            self.push_hit(HitCmd { x, y: thumb_y, width: thumb_w, height: thumb_h, id: ControlId::SelectPhoto(id.clone()) });
            self.thumbnail(id, x, thumb_y, thumb_w, thumb_h, self.shell.viewer.photo_id.as_ref() == Some(id));
            if self.shell.reviews.photo(id).liked { self.text(x + thumb_w - 22.0, thumb_y + thumb_h - 22.0, "♥", 16.0, LIKE); }
        }
        self.styled_button(24.0, y, 86.0, "← 上一张", ControlId::MovePhoto(-1), if index > 0 { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        self.styled_button(118.0, y, 86.0, "下一张 →", ControlId::MovePhoto(1), if index + 1 < ids.len() { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        let like = self.shell.viewer.photo_id.as_ref().is_some_and(|id| self.shell.reviews.photo(id).liked);
        self.styled_button(self.metrics.width / 2.0 - 78.0, y, 156.0, if like { "♥ 已喜欢 · 空格" } else { "♡ 喜欢 · 空格" }, ControlId::ToggleLike, if like { ButtonStyle::Selected } else { ButtonStyle::Standard });
        self.zoom_tools((self.metrics.width - 456.0) / 2.0, self.metrics.header_height() + 8.0);
    }

    fn groups(&mut self) {
        self.chrome(false);
        let narrow = self.metrics.narrow();
        let sidebar = library_sidebar_width(narrow);
        let header = self.metrics.header_height();
        self.fill(0.0, header, sidebar, self.metrics.height - header, SURFACE);
        let view = GroupViewport::new(self.metrics);
        let Some(snapshot) = &self.shell.snapshot else { return; };
        self.text(16.0, header + 16.0, format!("{} · {} 天", copy::DATES, snapshot.days.len()), 14.0, TEXT);
        let total = self.shell.reviews.counts(&self.shell.preview_order());
        let foot = self.metrics.height - 118.0;
        self.text(16.0, foot, "图库进度", 14.0, TEXT);
        self.text(16.0, foot + 24.0, format!("已处理 {} / {} 张", total.processed(), total.total), 14.0, SECONDARY);
        self.progress_bar(16.0, foot + 48.0, sidebar - 32.0, total.processed() as f64 / total.total.max(1) as f64);
        self.bounded_text(16.0, foot + 66.0, if self.shell.is_sample() { "示例仅演示标记" } else { "标记不移动原片" }, 14.0, SECONDARY, Some(sidebar - 32.0));
        let content_x = sidebar + 24.0;
        let content_w = library_content_width(self.metrics.width);
        if snapshot.days.is_empty() {
            self.center_text(content_x, header + 100.0, content_w, "图库中已没有照片", 22.0, TEXT);
            self.center_text(content_x, header + 142.0, content_w, "可在本次结果中放回原件。", 14.0, SECONDARY);
            return;
        }
        let offset = self.shell.date_offset.min(snapshot.days.len().saturating_sub(view.date_rows));
        let cover = pickpick_rules::library_cover_side(narrow);
        let mut y = header + 44.0;
        for day in snapshot.days.iter().skip(offset).take(view.date_rows) {
            let selected = self.shell.selected_day.as_deref() == Some(day.day_key.as_str());
            let counts = self.shell.reviews.counts(&day.ordered_ids);
            self.fill(8.0, y, sidebar - 16.0, view.date_row_height - 4.0, if selected { SELECTED } else { SURFACE });
            self.push_hit(HitCmd { x: 8.0, y, width: sidebar - 16.0, height: view.date_row_height - 4.0, id: ControlId::SelectDay(day.day_key.clone()) });
            if let Some(id) = day.ordered_ids.first() { self.thumbnail(id, 12.0, y + 6.0, cover, cover, selected); }
            let name_x = 20.0 + cover;
            self.bounded_text(name_x, y + 5.0, if day.day_key.is_empty() { copy::UNKNOWN_DAY.to_string() } else { day.day_key.replace('-', ".") }, 14.0, if selected { ACCENT } else { TEXT }, Some(sidebar - name_x - 8.0));
            self.bounded_text(name_x, y + 26.0, if counts.pending() == 0 { format!("{} 张 · 已完成", counts.total) } else { format!("{} 张 · 待选 {}", counts.total, counts.pending()) }, 14.0, SECONDARY, Some(sidebar - name_x - 8.0));
            y += view.date_row_height;
        }
        let Some(day) = snapshot.days.iter().find(|day| Some(&day.day_key) == self.shell.selected_day.as_ref()) else { return; };
        let counts = self.shell.reviews.counts(&day.ordered_ids);
        let groups = day.groups();
        self.text(content_x, header + 12.0, copy::day_heading(&day.day_key), 22.0, TEXT);
        self.text(content_x, header + 44.0, format!("共 {} 张照片 · {} 个分组", counts.total, groups.len()), 14.0, SECONDARY);
        self.text(content_x, header + 68.0, format!("保留 {}    喜欢 {}    待删除 {}", counts.kept, counts.liked, counts.deleted), 14.0, SECONDARY);
        let note = grouping_note(snapshot.source == GroupingSource::Sample, snapshot.source == GroupingSource::DateOnly, &day.day_key);
        self.bounded_text(content_x, header + 92.0, format!("当日分析 · {note}"), 14.0, TEXT, Some(content_w - 170.0));
        if !day.failures.is_empty() {
            let names = self.shell.manifest.iter().flat_map(|manifest| manifest.photos.iter()).map(|photo| (photo.id.as_str(), photo.files.first().map_or(photo.display_name.as_str(), |file| file.relative_name.as_str()))).collect::<std::collections::HashMap<_, _>>();
            let details = day.failures.iter().enumerate().map(|(index, failure)| {
                let name = names.get(failure.photo_id.as_str()).copied().unwrap_or("未匹配照片");
                format!("{}. {name} · {}", index + 1, failure.reason)
            }).collect::<Vec<_>>().join("\n");
            self.styled_button(content_x + content_w - 156.0, header + 82.0, 156.0, &format!("{} 张失败 · 详情", day.failures.len()), ControlId::TrashShowFull(details), ButtonStyle::Danger);
        }
        let residual = day.ordered_ids.iter().filter(|id| self.shell.is_residual(id)).count();
        let trash_label = if self.shell.is_sample() { format!("待删除 {} · 示例", counts.deleted) } else if residual > 0 { format!("待删除 {} · 残留 {residual}", counts.deleted) } else { format!("待删除 {}", counts.deleted) };
        let enabled = !self.shell.is_sample() && (counts.deleted > 0 || residual > 0);
        self.styled_button(content_x + content_w - 210.0, header + 14.0, 210.0, &trash_label, ControlId::TrashOpen, if enabled { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        let normal = day.normal_group.is_some();
        let total_rows = view.rows(groups.len(), normal);
        let last = view.last_offset(total_rows, normal);
        let offset = self.shell.group_offset.min(last);
        if last > 0 {
            let track = self.metrics.height - view.card_top - 8.0;
            let thumb = (track * view.visible_rows(offset, total_rows, normal) as f64 / total_rows as f64).max(28.0);
            let top = view.card_top + (track - thumb) * offset as f64 / last as f64;
            self.fill(content_x + content_w + 9.0, view.card_top, 5.0, track, DIVIDER);
            self.fill(content_x + content_w + 9.0, top, 5.0, thumb, SECONDARY);
        }
        let card_w = similar_card_width(content_w, day.similar_groups.len(), narrow);
        if !normal || day.similar_groups.is_empty() {
            let label = format!("{} · 无", if !normal { copy::NORMAL_PHOTOS } else { copy::SIMILAR_PHOTOS });
            self.bounded_text(content_x + content_w - 160.0, view.card_top, label, 14.0, SECONDARY, Some(160.0));
        }
        for (index, group) in groups.iter().enumerate() {
            let row = view.row_for(index, normal);
            if row < offset { continue; }
            let row_y = view.row_y(row, offset, normal);
            if row_y >= self.metrics.height { break; }
            let first = index == 0 || (normal && index == 1);
            if first {
                let kind = pages::group_kind_label(group.kind);
                let title = if group.kind == GroupKind::Normal { format!("{kind} · {} 张", group.member_ids.len()) } else { format!("{kind} · {} 组", day.similar_groups.len()) };
                self.text(content_x, row_y, title, 16.0, TEXT);
            }
            let y = row_y + if row <= usize::from(normal) { 26.0 } else { 0.0 };
            if y >= self.metrics.height { break; }
            let (x, width, image_h, label) = if group.kind == GroupKind::Normal {
                (content_x, content_w, normal_card_height(self.metrics.height), copy::NORMAL_PHOTOS.to_string())
            } else {
                let similar = index - usize::from(normal);
                (content_x + (similar % view.columns) as f64 * (card_w + similar_grid_gap(narrow)), card_w, similar_collage_height(self.metrics.height), format!("相似组 {:02}", similar + 1))
            };
            let height = view.row_height(row, normal);
            self.fill(x, y, width, height, if self.shell.group_focus == Some(index) { SELECTED } else { SURFACE });
            self.push_hit(HitCmd { x, y, width, height: height.min(self.metrics.height - y), id: ControlId::OpenGroup(group.group_id.clone()) });
            let image_x = x + 4.0;
            let image_y = y + 4.0;
            let image_w = width - 8.0;
            let image_h = image_h - 4.0;
            let cover = self.shell.reviews.group_review(&group.group_id).template_photo_id;
            let mut ids = group.member_ids.clone();
            if let Some(template) = cover.filter(|id| ids.contains(id)) { ids.retain(|id| id != &template); ids.insert(0, template); }
            if group.kind == GroupKind::Normal {
                let columns = normal_card_columns(image_w, ids.len());
                let sampled = normal_card_sample_ids(&ids, columns);
                let mut cell_x = image_x;
                for (id, cell_w) in sampled.iter().zip(normal_card_cell_widths(image_w, columns, 1.0)) {
                    self.thumbnail_with_fill(id, cell_x, image_y, cell_w, image_h, false, true);
                    cell_x += cell_w + 2.0;
                }
            } else if ids.len() >= 3 {
                let right_w = similar_three_right_column_width(image_w);
                let left_w = image_w - right_w - 2.0;
                self.thumbnail(&ids[0], image_x, image_y, left_w, image_h, false);
                for (i, id) in ids.iter().skip(1).take(2).enumerate() {
                    let cell_h = (image_h - 2.0) / 2.0;
                    self.thumbnail(id, image_x + left_w + 2.0, image_y + i as f64 * (cell_h + 2.0), right_w, cell_h, false);
                }
            } else {
                let count = ids.len().max(1);
                let cell_w = (image_w - 2.0 * (count - 1) as f64) / count as f64;
                for (i, id) in ids.iter().enumerate() { self.thumbnail(id, image_x + i as f64 * (cell_w + 2.0), image_y, cell_w, image_h, false); }
            }
            let group_counts = self.shell.reviews.counts(&group.member_ids);
            let state = if group_counts.pending() == 0 { "已完成" } else if group_counts.processed() > 0 { "继续挑选" } else if group.kind == GroupKind::Similar { "开始对比" } else { "开始挑选" };
            self.text(x + 12.0, y + height - 54.0, format!("{label} · {} 张", group_counts.total), 14.0, TEXT);
            self.bounded_text(x + width - 92.0, y + height - 54.0, state, 14.0, if group_counts.pending() == 0 { KEEP } else { ACCENT }, Some(84.0));
            let group_residual = group.member_ids.iter().filter(|id| self.shell.is_residual(id)).count();
            let detail = if group_residual > 0 { format!("{group_residual} 张残留须复核") } else { group_time_range(self.shell, &group.member_ids) };
            self.bounded_text(x + 12.0, y + height - 31.0, detail, 14.0, if group_residual > 0 { DELETE_TEXT } else { SECONDARY }, Some(width - 24.0));
            self.progress_bar(x + 4.0, y + height - 6.0, width - 8.0, group_counts.processed() as f64 / group_counts.total.max(1) as f64);
        }
    }

    fn pick(&mut self, part: PickPart) {
        match part {
            PickPart::Shortcuts => self.shortcuts(),
            PickPart::Template => self.template(),
            PickPart::Buffer => self.buffer(),
            PickPart::Single => self.single(),
            PickPart::Compare => self.compare(),
        }
    }

    fn decision_button(&mut self, x: f64, y: f64, width: f64, label: &str, decision: pickpick_rules::ReviewKeyDecision, style: ButtonStyle) {
        self.styled_button(x, y, width, label, ControlId::Decide(decision), if self.shell.decision_enabled(decision) { style } else { ButtonStyle::Disabled });
    }

    fn single(&mut self) {
        use pickpick_rules::ReviewKeyDecision::*;
        self.review_chrome(false);
        let canvas = self.canvas_rect(1);
        self.draw_canvas(canvas, 0, false);
        self.zoom_tools((self.metrics.width - 456.0) / 2.0, self.metrics.header_height() + 8.0);
        let y = self.metrics.height - 52.0;
        let x = (self.metrics.width - 680.0) / 2.0;
        self.decision_button(x, y, 218.0, &format!("{} · ← A", copy::MARK_DELETE), Delete, ButtonStyle::Danger);
        self.decision_button(x + 230.0, y, 218.0, &format!("♡ {} · 空格", copy::LIKE_AND_KEEP), LikeAndKeep, ButtonStyle::Standard);
        self.decision_button(x + 460.0, y, 218.0, &format!("✓ {} · D →", copy::KEEP), Keep, ButtonStyle::Primary);
        self.center_text(24.0, y - 26.0, self.metrics.width - 48.0, copy::MARK_DOES_NOT_MOVE, 14.0, SECONDARY);
    }

    fn compare(&mut self) {
        use pickpick_rules::ReviewKeyDecision::*;
        self.review_chrome(true);
        let canvas = self.canvas_rect(2);
        let gap = 8.0;
        let half = (canvas.2 - gap) / 2.0;
        self.draw_canvas((canvas.0, canvas.1, half, canvas.3), 0, true);
        self.draw_canvas((canvas.0 + half + gap, canvas.1, half, canvas.3), 1, true);
        self.zoom_tools((self.metrics.width - 456.0) / 2.0, self.metrics.header_height() + 8.0);
        let y = self.metrics.height - 52.0;
        let x = (self.metrics.width - 876.0) / 2.0;
        self.decision_button(x, y, 190.0, &format!("← {}", copy::KEEP_LEFT), KeepLeft, ButtonStyle::Standard);
        self.decision_button(x + 202.0, y, 206.0, &format!("{} · 空格", copy::KEEP_BOTH), KeepBoth, ButtonStyle::Primary);
        self.decision_button(x + 420.0, y, 254.0, &format!("{} · Delete", copy::DELETE_BOTH), DeleteBoth, ButtonStyle::Danger);
        self.decision_button(x + 686.0, y, 190.0, &format!("{} →", copy::KEEP_RIGHT), KeepRight, ButtonStyle::Standard);
        let pending = self.shell.current_group().map_or(0, |group| self.shell.reviews.pending(&group).len());
        self.center_text(24.0, y - 26.0, self.metrics.width - 48.0, if pending > 2 { "保留的照片将继续与下一张比较 · 标记不移动原片" } else { "当前为本组最后两张 · 标记不移动原片" }, 14.0, SECONDARY);
        self.decision_button(canvas.0 + half - 144.0, self.metrics.header_height() + 52.0, 140.0, "标记左侧待删除", KeepRight, ButtonStyle::Danger);
        self.decision_button(canvas.0 + canvas.2 - 144.0, self.metrics.header_height() + 52.0, 140.0, "标记右侧待删除", KeepLeft, ButtonStyle::Danger);
    }

    fn buffer(&mut self) {
        self.fill(0.0, 0.0, self.metrics.width, self.metrics.height, BACKGROUND);
        self.push_hit(HitCmd { x: 0.0, y: 0.0, width: self.metrics.width, height: self.metrics.height, id: ControlId::Back });
        self.review_chrome(false);
        let width = 600.0;
        let x = (self.metrics.width - width) / 2.0;
        let y = (self.metrics.height - 320.0) / 2.0;
        self.center_text(x, y, width, "✓", 44.0, KEEP);
        self.center_text(x, y + 70.0, width, copy::BUFFER_DONE, 28.0, TEXT);
        if let Some(group) = self.shell.current_group() {
            let counts = self.shell.reviews.counts(&group.member_ids);
            self.center_text(x, y + 122.0, width, format!("保留 {}     喜欢 {}     待删除 {}", counts.kept, counts.liked, counts.deleted), 18.0, TEXT);
        }
        if self.shell.show_auto_kept {
            self.center_text(x, y + 164.0, width, format!("{} · {}", copy::AUTO_KEPT_PREFIX, self.shell.auto_kept_name.as_deref().unwrap_or("")), 16.0, KEEP);
        }
        self.center_text(x, y + 206.0, width, copy::BUFFER_HINT, 14.0, SECONDARY);
        self.styled_button(x + 120.0, y + 248.0, 170.0, "撤回 · Ctrl+Z", ControlId::Undo, if self.shell.can_undo_public() { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        self.button(x + 310.0, y + 248.0, 170.0, copy::RETURN_GROUPS, ControlId::Back, true);
    }

    fn template(&mut self) {
        let Some(pickpick_core::AppDialog::Template { left, right }) = &self.shell.dialog else { return; };
        let width = 704.0_f64.min(self.metrics.width - 80.0);
        let height = 378.0;
        let x = (self.metrics.width - width) / 2.0;
        let y = (self.metrics.height - height) / 2.0;
        self.fill(x, y, width, height, SURFACE);
        self.text(x + 24.0, y + 20.0, copy::TEMPLATE_TITLE, 22.0, TEXT);
        self.button(x + width - 96.0, y + 16.0, 72.0, copy::CLOSE, ControlId::CancelDialog, false);
        self.text(x + 24.0, y + 60.0, copy::TEMPLATE_DETAIL, 14.0, SECONDARY);
        let cell = (width - 60.0) / 2.0;
        for (index, (id, label, side)) in [(left, "左侧 · ←", pickpick_rules::TemplateSide::Left), (right, "右侧 · →", pickpick_rules::TemplateSide::Right)].into_iter().enumerate() {
            let cell_x = x + 24.0 + index as f64 * (cell + 12.0);
            let style = if self.shell.template_ready() { ButtonStyle::Card } else { ButtonStyle::Disabled };
            self.card(cell_x, y + 94.0, cell, 246.0, ControlId::Template(side), style);
            self.thumbnail(id, cell_x + 6.0, y + 100.0, cell - 12.0, 186.0, false);
            self.center_text(cell_x + 8.0, y + 292.0, cell - 16.0, self.shell.display_name(id), 14.0, SECONDARY);
            self.center_text(cell_x, y + 314.0, cell, label, 16.0, TEXT);
        }
        if !self.shell.template_ready() { self.center_text(x, y + 348.0, width, "等待两侧真实缩略图载入后选择", 14.0, SECONDARY); }
    }

    fn shortcuts(&mut self) {
        let navigation = [
            ("通用", ""), ("选择文件夹（首页、浏览、分组、挑选）", "Ctrl+O"), ("快捷键帮助", "?"), ("返回、关闭、处理期间取消", "Esc"),
            ("放大 / 缩小 / 适应窗口", "+  −  R"), ("旋转、放大后平移", "工具按钮 / 拖动"),
            ("浏览", ""), ("上一张 / 下一张", "←  →"), ("切换喜欢", "空格 / 双击"),
            ("分组导航", ""), ("选择日期 / 切换分区焦点", "↑  ↓ / Tab"), ("定位组 / 打开组", "←  → / Enter"),
        ];
        let review = [
            ("正常组", ""), (copy::MARK_DELETE, "←  A"), (copy::KEEP, "→  D"), (copy::LIKE_AND_KEEP, "空格 / 双击"),
            ("相似组", ""), ("保留左侧 / 保留右侧", "←  →"), (copy::KEEP_BOTH, "空格"), (copy::DELETE_BOTH, "Delete / Backspace"),
            ("模板与撤回", ""), ("模板窗口选择左侧 / 右侧", "←  →"), (copy::CANCEL_TEMPLATE, "Esc"), ("挑选与完成页撤回", "Ctrl+Z"), ("完成页返回分组", "Esc / 点击空白"),
        ];
        let columns = [navigation.as_slice(), review.as_slice()];
        let rows = columns.iter().map(|column| column.len()).max().unwrap_or(1);
        let width = (self.metrics.width * 0.82).clamp(920.0, 1240.0).min(self.metrics.width - 32.0);
        let row_h = ((self.metrics.height - 142.0) / rows as f64).clamp(28.0, 44.0);
        let height = 88.0 + rows as f64 * row_h;
        let x = (self.metrics.width - width) / 2.0;
        let y = (self.metrics.height - height) / 2.0;
        let column_w = (width - 80.0) / 2.0;
        self.fill(x, y, width, height, SURFACE);
        self.text(x + 24.0, y + 20.0, copy::SHORTCUTS, 22.0, TEXT);
        self.button(x + width - 96.0, y + 16.0, 72.0, copy::CLOSE, ControlId::CancelDialog, false);
        for (column, items) in columns.iter().enumerate() {
            let left = x + 24.0 + column as f64 * (column_w + 32.0);
            for (index, &(label, key)) in items.iter().enumerate() {
                let top = y + 68.0 + index as f64 * row_h;
                let baseline = top + (row_h - 20.0) / 2.0;
                if key.is_empty() {
                    self.fill(left, top + row_h - 3.0, column_w, 1.0, DIVIDER);
                    self.text(left, baseline, label, 16.0, ACCENT);
                    continue;
                }
                let key_w = (column_w * 0.33).clamp(138.0, 164.0);
                let key_x = left + column_w - key_w;
                self.bounded_text(left, baseline, label, 15.0, TEXT, Some(column_w - key_w - 8.0));
                self.fill(key_x, top + 4.0, key_w, row_h - 8.0, BACKGROUND);
                self.center_text(key_x, baseline, key_w, key, 14.0, TEXT);
            }
        }
    }

    fn trash(&mut self, phase: TrashPhase) {
        let width = (self.metrics.width - 80.0).min(1000.0);
        let x = (self.metrics.width - width) / 2.0;
        let left = x + 24.0;
        let inner = width - 48.0;
        let footer = self.metrics.height - 114.0;
        self.fill(x, 32.0, width, self.metrics.height - 64.0, SURFACE);
        let title = match phase {
            TrashPhase::Manifest => copy::TRASH_TITLE,
            TrashPhase::Confirm => copy::TRASH_CONFIRM_TITLE,
            TrashPhase::Executing if self.shell.trash.as_ref().is_some_and(|trash| trash.phase == TrashPhase::Result) => "正在放回暂存原件",
            TrashPhase::Executing => copy::TRASH_PROGRESS,
            TrashPhase::Result => copy::TRASH_RESULT_TITLE,
        };
        self.text(left, 50.0, title, 22.0, TEXT);
        let Some(trash) = self.shell.trash.as_ref() else { return; };
        let album = self.shell.manifest.as_ref().map_or(trash.album_name.as_str(), |manifest| manifest.name.as_str());
        self.bounded_text(left, 86.0, format!("{} · {}", album, copy::day_heading(&trash.day_key)), 14.0, SECONDARY, Some(inner));
        match phase {
            TrashPhase::Manifest => {
                let (selected_count, available) = trash.selection_state(None);
                let all = available > 0 && selected_count == available;
                self.styled_button(left + inner - 112.0, 50.0, 112.0, if all { "取消全选" } else { "全选" },
                    ControlId::TrashToggleAll, if available == 0 { ButtonStyle::Disabled } else { ButtonStyle::Standard });
                self.bounded_text(left, 112.0, copy::TRASH_RULE, 14.0, SECONDARY, Some(inner));
                let top = 144.0;
                let row_h = 84.0;
                let visible = ((footer - 8.0 - top) / row_h).floor().max(1.0) as usize;
                self.list.scroll_limit = trash.rows.len().saturating_sub(visible);
                let offset = trash.list_offset.min(self.list.scroll_limit);
                if trash.rows.is_empty() { self.center_text(left, top + 40.0, inner, copy::TRASH_EMPTY, 16.0, SECONDARY); }
                let mut previous_group = "";
                for (index, row) in trash.rows.iter().skip(offset).take(visible).enumerate() {
                    let y = top + index as f64 * row_h;
                    let selected = trash.selected.contains(&row.photo_id);
                    let locked = !row.selectable();
                    self.fill(left, y, inner, row_h - 6.0, if selected { SELECTED } else { BACKGROUND });
                    self.card(left + 4.0, y + 4.0, inner - 354.0, row_h - 14.0, ControlId::TrashToggle(row.photo_id.clone()),
                        ButtonStyle::Checkbox { checked: selected, locked });
                    self.thumbnail(&row.photo_id, left + 50.0, y + 5.0, 68.0, 68.0, false);
                    let name_x = left + 130.0;
                    let text_w = Some(inner - 490.0);
                    let text_y = if locked { y + 6.0 } else { y + 15.0 };
                    self.bounded_text(name_x, text_y, row.display_name.clone(), 16.0, TEXT, text_w);
                    let mut state = format!("{} · {} 个文件{}", row.group_title, row.file_count, if row.file_count > 1 { " · 配对" } else { "" });
                    self.bounded_text(name_x, text_y + 24.0, state.clone(), 14.0, SECONDARY, text_w);
                    if locked {
                        let reasons = [
                            row.conflict.then_some(copy::TRASH_CONFLICT),
                            row.residual.then_some(copy::TRASH_RESIDUAL),
                            row.image_blocked.then_some("图像待复核"),
                        ].into_iter().flatten().collect::<Vec<_>>().join(" · ");
                        state.push_str(" · ");
                        state.push_str(&reasons);
                        self.bounded_text(name_x, y + 52.0, reasons, 14.0, DELETE_TEXT, text_w);
                    }
                    let details = format!("{}\n{}\n{}{}", row.display_name, state, row.relative_names.join("\n"), if row.other_side.is_empty() { String::new() } else { format!("\n未显示侧：{}", row.other_side) });
                    let actions_y = y + 21.0;
                    self.button(left + inner - 222.0, actions_y, 64.0, "全文", ControlId::TrashShowFull(details), false);
                    self.button(left + inner - 150.0, actions_y, 64.0, "复核", ControlId::TrashReview(row.photo_id.clone()), false);
                    self.button(left + inner - 78.0, actions_y, 70.0, copy::TRASH_CLEAR, ControlId::TrashClear(row.photo_id.clone()), false);
                    if row.group_title != previous_group {
                        let (checked, eligible) = trash.selection_state(Some(&row.group_title));
                        if eligible > 1 {
                            self.styled_button(left + inner - 348.0, actions_y, 120.0, if checked == eligible { "取消整组" } else { "全选本组" },
                                ControlId::TrashToggleGroup(row.group_title.clone()), ButtonStyle::Quiet);
                        }
                    }
                    previous_group = &row.group_title;
                }
                let (photos, files) = trash_counts(self.shell);
                self.text(left, footer, copy::selected_trash(photos, files), 16.0, TEXT);
                self.bounded_text(left + inner - 164.0, footer, format!("{} / {} 行", (offset + visible).min(trash.rows.len()), trash.rows.len()), 14.0, SECONDARY, Some(164.0));
                self.button(left, footer + 30.0, 94.0, "关闭清单", ControlId::CancelDialog, false);
                self.styled_button(left + 102.0, footer + 30.0, 146.0, "撤销选中标记", ControlId::TrashClearSelected, if photos > 0 { ButtonStyle::Standard } else { ButtonStyle::Disabled });
                if self.list.scroll_limit > 0 {
                    self.button(left + 256.0, footer + 30.0, 56.0, "上", ControlId::TrashScroll(-1), false);
                    self.button(left + 320.0, footer + 30.0, 56.0, "下", ControlId::TrashScroll(1), false);
                }
                self.styled_button(left + inner - 206.0, footer + 30.0, 206.0, "核对所选文件…", ControlId::TrashConfirmRequest, if photos > 0 { ButtonStyle::Primary } else { ButtonStyle::Disabled });
            }
            TrashPhase::Confirm => {
                self.text(left, 116.0, format!("{} 张照片 · {} 个文件", trash.frozen_photos, trash.frozen_files), 18.0, TEXT);
                self.fill(left, 148.0, inner, 78.0, BACKGROUND);
                self.text(left + 12.0, 156.0, copy::TRASH_CONFIRM_NOTE, 14.0, TEXT);
                self.text(left + 12.0, 178.0, copy::TRASH_SYSTEM_RESTORE, 14.0, SECONDARY);
                if let Some(bytes) = self.shell.confirmation_bytes() { self.text(left + 12.0, 200.0, format!("本次额外复制约 {bytes} 字节"), 14.0, SECONDARY); }
                let mut lines = vec![format!("保护目录：{}", trash.protect_dir), "冻结文件清单（执行顺序）".to_string()];
                let by_path = trash.rows.iter().filter(|row| trash.selected.contains(&row.photo_id)).flat_map(|row| row.relative_names.iter().map(move |name| (name.as_str(), row))).collect::<std::collections::HashMap<_, _>>();
                let mut preceding = None;
                let mut photo_index = 0;
                for (index, name) in trash.frozen_names.iter().enumerate() {
                    let row = by_path.get(name.as_str()).copied();
                    let id = row.map(|row| row.photo_id.as_str());
                    if id != preceding || index == 0 {
                        photo_index += 1;
                        lines.push(format!("照片 {photo_index} · {}", row.map_or("文件".to_string(), |row| if row.file_count > 1 { format!("配对 · {} 个文件", row.file_count) } else { "单个文件".to_string() })));
                        preceding = id;
                    }
                    lines.push(format!("{}. {}{}", index + 1, name, if row.is_some_and(|row| row.other_side == *name) { " · 未显示侧" } else { "" }));
                }
                self.scroll_lines(left, 240.0, inner, footer - 8.0, trash.list_offset, &lines);
                self.text(left, footer, "执行前再次核对冻结目标及磁盘身份", 14.0, SECONDARY);
                self.button(left, footer + 30.0, 100.0, "返回清单", ControlId::TrashBackToManifest, false);
                self.button(left + 108.0, footer + 30.0, 64.0, "上", ControlId::TrashScroll(-1), false);
                self.button(left + 180.0, footer + 30.0, 64.0, "下", ControlId::TrashScroll(1), false);
                self.button(left + inner - 266.0, footer + 30.0, 266.0, &copy::move_files(trash.frozen_files), ControlId::TrashExecute(trash.operation_id), true);
            }
            TrashPhase::Executing => {
                self.center_text(left, 184.0, inner, "正在处理经确认的文件", 22.0, TEXT);
                self.center_text(left, 230.0, inner, if trash.phase == TrashPhase::Result { "正在按身份放回暂存原件" } else { "正在核对、复制并保护原件" }, 16.0, SECONDARY);
                self.center_text(left, 272.0, inner, "Esc 可在当前项完成后停止 · 正在等待文件操作返回", 14.0, SECONDARY);
            }
            TrashPhase::Result => {
                let restored = trash.recorded.iter().filter(|item| item.restored).count();
                let remaining = trash.recorded.len().saturating_sub(restored);
                self.text(left, 118.0, format!("已暂存 {} 个 · 已放回 {restored} 个 · 待放回/核对 {remaining} 个", trash.moved_files), 18.0, TEXT);
                let mut lines = trash.result_lines.clone();
                lines.extend(trash.restore_lines.clone());
                if trash.moved_files == 0 { lines.insert(0, copy::TRASH_NOTHING_MOVED.to_string()); }
                self.scroll_lines(left, 154.0, inner, footer - 8.0, trash.list_offset, &lines);
                self.styled_button(left, footer + 30.0, 110.0, copy::TRASH_RESTORE, ControlId::TrashRestore, if remaining > 0 { ButtonStyle::Standard } else { ButtonStyle::Disabled });
                self.styled_button(left + 118.0, footer + 30.0, 130.0, "打开保护目录", ControlId::TrashOpenProtect, if self.shell.protect_dir_available { ButtonStyle::Standard } else { ButtonStyle::Disabled });
                self.button(left + 256.0, footer + 30.0, 56.0, "上", ControlId::TrashScroll(-1), false);
                self.button(left + 320.0, footer + 30.0, 56.0, "下", ControlId::TrashScroll(1), false);
                if self.shell.can_reconcile() { self.button(left + inner - 240.0, footer + 30.0, 140.0, "重试核对磁盘", ControlId::ReconcileLibrary, false); }
                self.button(left + inner - 92.0, footer + 30.0, 92.0, copy::TRASH_DONE, ControlId::TrashDismiss, true);
            }
        }
    }

    fn recovery(&mut self) {
        let width = (self.metrics.width - 80.0).min(1000.0);
        let left = (self.metrics.width - width) / 2.0 + 24.0;
        self.fill(left - 24.0, 32.0, width, self.metrics.height - 64.0, SURFACE);
        self.text(left, 50.0, "保护记录 · 启动对账", 22.0, TEXT);
        self.bounded_text(left, 88.0, "启动时只对账。每次显式放回一份暂存原件，回收站副本保留，无自动续删。", 14.0, SECONDARY, Some(width - 48.0));
        let candidate = self.shell.recovery_candidate.as_ref();
        let top = if let Some((token, relative)) = candidate {
            let prefix = format!("操作 {token} ");
            let record = self.shell.recovery_lines.iter().skip_while(|line| !line.starts_with(&prefix)).skip(1).take_while(|line| !line.starts_with("操作 ")).find(|line| line.starts_with(&format!("未完成 {relative} 阶段 ")));
            let detail = record.map_or_else(|| format!("保护记录尾号 {}", &token[token.len().saturating_sub(8)..]), |line| line.to_string());
            self.fill(left, 118.0, width - 48.0, 76.0, BACKGROUND);
            self.bounded_text(left + 10.0, 128.0, format!("下一份：{relative}"), 16.0, TEXT, Some(width - 142.0));
            let original = record.and_then(|line| line.split_once(" 原路径 ")).and_then(|(_, value)| value.split_once(" 暂存 " )).map(|(path, _)| path).unwrap_or("原路径见保护记录");
            self.bounded_text(left + 10.0, 156.0, format!("记录尾号 {} · {original}", &token[token.len().saturating_sub(8)..]), 14.0, SECONDARY, Some(width - 142.0));
            self.button(left + width - 128.0, 136.0, 70.0, "全文", ControlId::TrashShowFull(detail), false);
            210.0
        } else {
            self.text(left, 124.0, "当前没有可显式放回的暂存原件", 16.0, SECONDARY);
            158.0
        };
        self.scroll_lines(left, top, width - 48.0, self.metrics.height - 122.0, self.shell.recovery_offset, &self.shell.recovery_lines);
        let footer = self.metrics.height - 90.0;
        self.button(left, footer, 88.0, copy::CLOSE, ControlId::CancelDialog, false);
        self.button(left + 98.0, footer, 64.0, "上", ControlId::TrashScroll(-1), false);
        self.button(left + 172.0, footer, 64.0, "下", ControlId::TrashScroll(1), false);
        let id = candidate.map_or_else(|| ControlId::TrashRetry { token: String::new(), relative: String::new() }, |(token, relative)| ControlId::TrashRetry { token: token.clone(), relative: relative.clone() });
        self.styled_button(left + width - 268.0, footer, 220.0, "放回上述暂存原件", id, if candidate.is_some() { ButtonStyle::Standard } else { ButtonStyle::Disabled });
    }

    fn scroll_lines(&mut self, x: f64, y: f64, width: f64, bottom: f64, offset: usize, lines: &[String]) {
        self.line_rows(x, y, width, bottom, offset, &wrap_lines(lines, width));
    }

    fn line_rows(&mut self, x: f64, y: f64, width: f64, bottom: f64, offset: usize, wrapped: &[String]) {
        let row = 22.0;
        let visible = ((bottom - y) / row).floor().max(1.0) as usize;
        self.list.scroll_limit = wrapped.len().saturating_sub(visible);
        let offset = offset.min(self.list.scroll_limit);
        let mut cursor = y;
        for line in wrapped.iter().skip(offset).take(visible) {
            if cursor + row > bottom {
                break;
            }
            self.bounded_text(x, cursor, line, 14.0, TEXT, Some(width));
            cursor += row;
        }
    }

    fn chrome(&mut self, preview: bool) {
        let width = self.metrics.width;
        self.fill(0.0, 0.0, width, self.metrics.header_height(), SURFACE);
        self.fill(0.0, self.metrics.header_height() - 1.0, width, 1.0, DIVIDER);
        self.button(12.0, 12.0, 96.0, copy::RETURN_HOME, ControlId::Back, false);
        let pick_x = width - 360.0;
        if let Some(manifest) = &self.shell.manifest {
            {
                self.bounded_text(120.0, if self.shell.notice.is_some() && self.shell.dialog.is_none() { 8.0 } else { 20.0 }, format!("{} · {}", manifest.name, copy::photo_count(manifest.photos.len())), 14.0, TEXT, Some(pick_x - 132.0));
            }
        }
        self.button(pick_x, 12.0, 110.0, copy::PREVIEW_TITLE, ControlId::SwitchPreview, preview);
        self.button(pick_x + 120.0, 12.0, 110.0, copy::PICK_TITLE, ControlId::SwitchPick, !preview);
        self.button(width - 110.0, 12.0, 90.0, copy::SHORTCUTS, ControlId::Help, false);
    }

    fn review_chrome(&mut self, _comparing: bool) {
        let width = self.metrics.width;
        let header = self.metrics.header_height();
        self.fill(0.0, 0.0, width, header, SURFACE);
        self.button(12.0, 9.0, 144.0, "← 返回分组", ControlId::Back, false);
        if let Some(group) = self.shell.current_group() {
            let title = if group.kind == GroupKind::Normal { copy::NORMAL_PHOTOS.to_string() } else {
                let number = self.shell.snapshot.as_ref().and_then(|snapshot| snapshot.days.iter().find(|day| Some(&day.day_key) == self.shell.selected_day.as_ref())).and_then(|day| day.similar_groups.iter().position(|item| item.group_id == group.id)).map_or(1, |index| index + 1);
                format!("相似组 {number:02}")
            };
            let counts = self.shell.reviews.counts(&group.member_ids);
            let status = if group.kind == GroupKind::Similar { format!("剩余 {} 张", counts.pending()) } else { format!("{} / {}", (counts.processed() + 1).min(counts.total), counts.total) };
            self.center_text(170.0, if self.shell.notice.is_some() { 5.0 } else { 16.0 }, width - 440.0, format!("{title}   ·   {status}"), 16.0, TEXT);
            if let Some(notice) = &self.shell.notice { self.center_text(170.0, 27.0, width - 440.0, notice.clone(), 14.0, DELETE_TEXT); }
            self.progress_bar(0.0, header - 5.0, width, counts.processed() as f64 / counts.total.max(1) as f64);
        }
        self.styled_button(width - 254.0, 9.0, 140.0, "撤回 · Ctrl+Z", ControlId::Undo, if self.shell.can_undo_public() { ButtonStyle::Quiet } else { ButtonStyle::Disabled });
        self.button(width - 108.0, 9.0, 92.0, copy::SHORTCUTS, ControlId::Help, false);
    }

    fn tool_row(&self, x: f64, y: f64) -> (f64, f64) {
        if x + 456.0 > self.metrics.width - 24.0 {
            (24.0, y - 44.0)
        } else {
            (x, y)
        }
    }

    fn zoom_tools(&mut self, x: f64, y: f64) {
        let (x, y) = self.tool_row(x, y);
        let zoom = self.shell.canvas.zoom;
        self.styled_button(x, y, 40.0, "−", ControlId::ZoomOut, if zoom > crate::canvas::ZOOM_FIT { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        let label = if (zoom - 1.0).abs() < 0.001 { copy::FIT.to_string() } else { format!("{zoom:.1} 倍") };
        self.button(x + 46.0, y, 72.0, &label, ControlId::Fit, false);
        self.styled_button(x + 124.0, y, 40.0, "+", ControlId::ZoomIn, if zoom < crate::canvas::ZOOM_MAX { ButtonStyle::Standard } else { ButtonStyle::Disabled });
        self.button(x + 170.0, y, 72.0, "↶ 90°", ControlId::RotateLeft, false);
        self.button(x + 248.0, y, 72.0, "↷ 90°", ControlId::Rotate, false);
        if self.shell.can_switch_source() {
            self.styled_button(x + 326.0, y, 62.0, "JPG", ControlId::SetSource(DisplaySource::Jpeg), if self.shell.source == DisplaySource::Jpeg { ButtonStyle::Selected } else { ButtonStyle::Standard });
            self.styled_button(x + 394.0, y, 62.0, "RAW", ControlId::SetSource(DisplaySource::Raw), if self.shell.source == DisplaySource::Raw { ButtonStyle::Selected } else { ButtonStyle::Standard });
        } else {
            let sources = self.shell.slots.iter().filter_map(|slot| slot.key.as_ref()).map(|key| source_name(self.shell, key)).collect::<Vec<_>>();
            self.center_text(x + 326.0, y + 9.0, 130.0, if sources.len() > 1 && sources[0] != sources[1] { "两侧固定来源".to_string() } else { sources.first().map_or("固定来源".to_string(), |source| format!("{source} · 固定")) }, 14.0, SECONDARY);
        }
    }

    fn canvas_rect(&self, panes: usize) -> (f64, f64, f64, f64) {
        let top = self.metrics.header_height() + if panes == 2 { 94.0 } else { 54.0 };
        // Reserve a caption row outside the photo scissor, before the filmstrip or tools.
        let bottom = if self.shell.route == AppRoute::Preview { 178.0 } else { 112.0 };
        (24.0, top, self.metrics.width - 48.0, (self.metrics.height - top - bottom).max(80.0))
    }

    fn draw_canvas(&mut self, rect: (f64, f64, f64, f64), slot: usize, clip_pair: bool) {
        let _ = clip_pair;
        self.fill(rect.0, rect.1, rect.2, rect.3, CANVAS);
        let texture = &self.shell.slots[slot];
        if texture.rgba.is_some() {
            self.list.holes.push(RectCmd {
                x: rect.0,
                y: rect.1,
                width: rect.2,
                height: rect.3,
                color: CANVAS,
            });
            let (image_w, image_h) = placed_size(f64::from(texture.width), f64::from(texture.height), self.shell.canvas.rotation_degrees);
            let fit = if image_w <= 0.0 || image_h <= 0.0 {
                1.0
            } else {
                (rect.2 / image_w).min(rect.3 / image_h)
            };
            let scale = fit * self.shell.canvas.zoom;
            let drawn_w = image_w * scale;
            let drawn_h = image_h * scale;
            let (pan_x, pan_y) = crate::canvas::clamp_pan(
                self.shell.canvas.pan_x,
                self.shell.canvas.pan_y,
                rect.2,
                rect.3,
                f64::from(texture.width),
                f64::from(texture.height),
                self.shell.canvas.zoom,
                self.shell.canvas.rotation_degrees,
            );
            self.list.photos.push(PhotoCmd {
                slot,
                x: rect.0 + (rect.2 - drawn_w) / 2.0 + pan_x,
                y: rect.1 + (rect.3 - drawn_h) / 2.0 + pan_y,
                width: drawn_w,
                height: drawn_h,
                rotation: self.shell.canvas.rotation_degrees,
            });
        }
        if texture.key.is_some() {
            if self.shell.route == AppRoute::Review {
                if let Some(photo) = texture.key.as_ref().and_then(|key| self.shell.photo(&key.photo_id)) {
                    let time = if photo.captured.year > 0 { format!("{:02}:{:02}:{:02}", photo.captured.hour, photo.captured.minute, photo.captured.second) } else { "拍摄时间未知".to_string() };
                    self.bounded_text(rect.0 + rect.2 - 118.0, rect.1 + rect.3 + 2.0, time, 14.0, SECONDARY, Some(110.0));
                }
            }
            let page_label_space = if self.shell.route == AppRoute::Preview { 150.0 } else { 118.0 };
            self.bounded_text(rect.0 + 16.0, rect.1 + rect.3 + 2.0, self.source_label(slot), 14.0, TEXT, Some(rect.2 - 32.0 - page_label_space));
        }
        if let Some(message) = &texture.failure {
            let lines = wrap_lines(std::slice::from_ref(message), rect.2 - 48.0);
            let top = rect.1 + 24.0;
            let bottom = rect.1 + rect.3 - 60.0;
            let text_y = (rect.1 + rect.3 / 2.0 - (lines.len().saturating_sub(1) as f64 * 11.0)).max(top);
            let button_y = (text_y + lines.len() as f64 * 22.0 + 2.0).min(bottom);
            self.line_rows(rect.0 + 24.0, text_y, rect.2 - 48.0, button_y, 0, &lines);
            self.button(rect.0 + 24.0, button_y, 88.0, "重试", ControlId::RetryImage(slot), false);
        }
        if let Some(histogram) = &texture.histogram {
            let (x, y) = histogram_origin(rect.0, rect.1);
            let (box_w, box_h) = histogram_box();
            self.fill(x, y, box_w, box_h, Srgb::rgb(0x101820).with_alpha(180));
            self.text(x + 7.0, y + 4.0, "RGB", 12.0, SURFACE);
            self.list.histograms.push(HistogramCmd {
                x,
                y,
                red: histogram.red,
                green: histogram.green,
                blue: histogram.blue,
            });
        }
    }

    fn source_label(&self, slot: usize) -> String {
        let texture = &self.shell.slots[slot];
        let Some(key) = texture.key.as_ref() else { return "等待载入原图".to_string(); };
        let photo = self.shell.photo(&key.photo_id);
        let name = photo.and_then(|photo| crate::canvas::source_file(photo, key.source)).map(|file| file.relative_name.clone()).unwrap_or_else(|| self.shell.display_name(&key.photo_id));
        let source = source_name(self.shell, key);
        let residual = if self.shell.is_residual(&key.photo_id) { " · 配对残留须复核" } else { "" };
        let state = if texture.failure.is_some() { "失败" } else if texture.rgba.is_some() { if key.source == DisplaySource::Raw { "真实显影" } else { "已载入" } } else { "载入中" };
        format!("{source} · {state}{residual} · {name}")
    }

}

fn group_time_range(shell: &Shell, ids: &[String]) -> String {
    let time = |id: &String| shell.photo(id).filter(|photo| photo.captured.year > 0).map(|photo| format!("{:02}:{:02}", photo.captured.hour, photo.captured.minute));
    match (ids.first().and_then(time), ids.last().and_then(time)) {
        (Some(first), Some(last)) if first != last => format!("{first} – {last}"),
        (Some(first), _) => first,
        _ => "拍摄时间未知".to_string(),
    }
}

fn source_name(shell: &Shell, key: &crate::canvas::OriginalRequestKey) -> String {
    if key.source == DisplaySource::Raw { return "RAW".to_string(); }
    let photo = shell.photo(&key.photo_id);
    if photo.is_some_and(|photo| photo.sample.is_some()) { return "示例".to_string(); }
    let file = photo.and_then(|photo| crate::canvas::source_file(photo, key.source));
    if file.is_some_and(|file| file.kind == pickpick_core::FileKind::Other) {
        return file.and_then(|file| file.relative_name.rsplit_once('.')).map_or("图像".to_string(), |(_, ext)| ext.to_ascii_uppercase());
    }
    "JPG".to_string()
}

fn trash_counts(shell: &Shell) -> (usize, usize) {
    let Some(trash) = &shell.trash else {
        return (0, 0);
    };
    let photos = trash.selected.len();
    let files = trash
        .rows
        .iter()
        .filter(|row| trash.selected.contains(&row.photo_id))
        .map(|row| row.file_count)
        .sum();
    (photos, files)
}

impl Shell {
    fn can_undo_public(&self) -> bool {
        self.current_group()
            .map(|group| !self.reviews.group_review(&group.id).history.is_empty())
            .unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::ControlId;

    #[test]
    fn histogram_is_inset_from_the_canvas_not_the_window() {
        let mut shell = Shell::new();
        shell.on_control(ControlId::Sample("alpineTrip".to_string()), 0);
        shell.on_control(ControlId::ChoosePreview, 1000);
        let list = present(&shell, 1360.0, 860.0);
        let histogram = list.histograms.first().expect("histogram");
        let hole = list.holes.first().expect("canvas");
        assert_eq!((histogram.x, histogram.y), histogram_origin(hole.x, hole.y));
        assert!(histogram.x > 12.0);
        assert_ne!(histogram.y, 12.0);
        let joined = list.texts.iter().map(|text| text.text.clone()).collect::<Vec<_>>().join("\n");
        assert!(joined.contains(copy::DROP_TITLE) || joined.contains("张"));
        assert!(!joined.contains(copy::NOT_ANALYZED));
    }

    #[test]
    fn home_has_no_sample_controls() {
        let shell = Shell::new();
        let list = present(&shell, 1360.0, 860.0);
        let joined = list.texts.iter().map(|text| text.text.as_str()).collect::<Vec<_>>().join("\n");
        assert!(joined.contains("将照片文件夹拖到这里"));
        assert!(!list.hits.iter().any(|hit| matches!(hit.id, ControlId::Sample(_))));
        assert!(joined.contains("选择文件夹"));
        assert!(joined.contains(copy::SAFETY_CONFIRMED));
        assert!(list.icons.iter().any(|icon| icon.kind == IconKind::Brand));
    }
}
