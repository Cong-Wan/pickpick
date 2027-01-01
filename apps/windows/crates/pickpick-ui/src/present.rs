// version: 1.2
// author: wilbur
// decription: 首页、分析历史、日期分组、原件恢复与画布指令

//! 布局用 DIP。直方图用画布显示区域的左上角加 12，不跟窗口左上角，也不跟放大后的图像。

#[path = "gallery.rs"]
mod gallery;
#[path = "library.rs"]
mod library;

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
    pub radius: f64,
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
    pub bold: bool,
    pub suffix: Option<(String, f32)>,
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
    Brand, Prints, Keyboard, Folder, Shield, Key, Close, Info, Eye, List,
    Back, Next, Stack, Photo, Calendar, Check, Heart, Bin,
}

#[derive(Clone, Debug, PartialEq)]
pub struct IconCmd {
    pub kind: IconKind,
    pub x: f64,
    pub y: f64,
    pub size: f64,
    pub color: Srgb,
    pub overlay: bool,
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
    Folder,
    Close,
    Day(bool),
    Tile(bool),
    Segment(bool),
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
    pub clip: Option<RectCmd>,
}

#[derive(Clone, Debug)]
pub struct DisplayList {
    pub rects: Vec<RectCmd>,
    pub decals: Vec<RectCmd>,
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
        self.rects == other.rects && self.holes == other.holes && self.decals == other.decals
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
            decals: Vec::new(),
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
            let tint = if surface == Surface::OpenMode { 0xC5C9CE } else { 0xDDE2E9 };
            pen.fill(0.0, 0.0, width, height, Srgb::rgb(tint));
        }
        match surface {
            Surface::Home => pen.home(),
            Surface::OpenMode => pen.mode(),
            Surface::Analysis => pen.analysis(),
            Surface::Preview => pen.preview(),
            Surface::DateGroups => pen.groups(),
            Surface::Pick(part) if pages::is_pick(surface) => pen.pick(part),
            Surface::Pick(_) => {}
            Surface::Trash(phase) => pen.trash(phase),
            Surface::Recovery => pen.recovery(),
            Surface::History => pen.history(),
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
            let title = if shell.dialog == Some(pickpick_core::AppDialog::Recovery) {
                if shell.full_text.as_ref() == Some(&shell.recovery.original) { "原件放回位置" } else { "本机恢复记录" }
            } else if shell.dialog == Some(pickpick_core::AppDialog::History) { "文件夹路径" } else { "全文" };
            pen.text(48.0, 28.0, title, 20.0, TEXT);
        }
        let lines = vec![shell.full_text.clone().unwrap_or_default()];
        pen.scroll_lines(48.0, text_top, width - 96.0, height - 120.0, shell.full_offset, &lines);
        pen.button(48.0, height - 72.0, 88.0, copy::CLOSE, ControlId::CancelDialog, false);
        if pen.list.scroll_limit > 0 {
            pen.button(148.0, height - 72.0, 72.0, "上", ControlId::TrashScroll(-1), false);
            pen.button(228.0, height - 72.0, 72.0, "下", ControlId::TrashScroll(1), false);
        }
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
                    pen.bounded_text(56.0, 30.0, notice.clone(), 13.0, DELETE_TEXT, Some(width / 2.0 - 190.0));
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

#[allow(non_snake_case)]
fn pathTail(path: &str, maxChars: usize) -> String {
    let count = path.chars().count();
    if count <= maxChars {
        return path.to_string();
    }
    let start = path.char_indices().nth(count - maxChars).map_or(0, |(index, _)| index);
    format!("…{}", &path[start..])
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
        self.round(x, y, width, height, 0.0, color);
    }

    fn round(&mut self, x: f64, y: f64, width: f64, height: f64, radius: f64, color: Srgb) {
        let rect = RectCmd { x, y, width, height, radius, color };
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
            bold: false,
            suffix: None,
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
        texts.push(TextCmd { x: x + 8.0, y: y + 8.0, text: label.to_string(), size: 16.0, color, max_width: Some(width - 16.0), centered: true, bold: false, suffix: None });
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
        self.round(x, y, width, 5.0, 2.5, DIVIDER);
        if fraction > 0.0 { self.round(x, y, width * fraction.clamp(0.0, 1.0), 5.0, 2.5, ACCENT); }
    }

    fn thumbnail(&mut self, photo_id: &str, x: f64, y: f64, width: f64, height: f64, selected: bool) {
        self.thumbnail_with_fill(photo_id, x, y, width, height, selected, false);
    }

    fn thumbnail_with_fill(&mut self, photo_id: &str, x: f64, y: f64, width: f64, height: f64, selected: bool, sparse: bool) {
        let Some(key) = self.shell.thumbnail_key(photo_id) else { return; };
        let value = self.shell.thumbnail(&key).cloned();
        let gallery = self.shell.route == AppRoute::Groups && !self.overlay;
        let inset = if gallery { 0.0 } else { 2.0 };
        if !gallery { self.fill(x, y, width, height, if selected { ACCENT } else { CANVAS }); }
        if selected && !gallery && !matches!(value, Some(Ok(_))) {
            self.fill(x + 2.0, y + 2.0, width - 4.0, height - 4.0, CANVAS);
        }
        let clip = self.list.buttons.last().filter(|_| gallery).map(|button| {
            let hit = &button.hit;
            if matches!(button.style, ButtonStyle::Day(_)) {
                RectCmd { x, y, width, height, radius: 6.0, color: CANVAS }
            } else {
                RectCmd { x: hit.x + 1.0, y: hit.y + 1.0, width: hit.width - 2.0, height: hit.height - 2.0, radius: 12.0, color: CANVAS }
            }
        });
        self.list.thumbnails.push(ThumbnailCmd { key: key.clone(), x: x + inset, y: y + inset, width: width - inset * 2.0, height: height - inset * 2.0, selected, sparse, overlay: self.overlay, value: value.clone(), clip });
        match value {
            None if gallery => {}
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
        self.round(x, y, 420.0, 248.0, 20.0, SURFACE);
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
            ("分组导航", ""), (copy::RETURN_HOME, "Esc"), ("选择日期 / 切换分区焦点", "↑  ↓ / Tab"), ("定位组 / 打开组", "←  → / Enter"),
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
        let recovery = &self.shell.recovery;
        let height = if recovery.candidate.is_some() { 292.0 } else { 238.0 };
        let x = (self.metrics.width - 558.0) / 2.0;
        let y = (self.metrics.height - height) / 2.0;
        self.round(x, y, 558.0, height, 20.0, SURFACE);
        self.icon(IconKind::Shield, x + 27.0, y + 29.0, 23.0, ACCENT);
        self.text(x + 59.0, y + 26.0, "原件恢复", 21.0, TEXT);
        self.bold();
        self.card(x + 506.0, y + 25.0, 28.0, 28.0, ControlId::CancelDialog, ButtonStyle::Close);
        self.icon(IconKind::Close, x + 513.0, y + 32.0, 14.0, TEXT);
        self.text(x + 28.0, y + 69.0, "本机回收照片时会暂存原件。重新安装后仍可放回，回收站中的副本会保留。", 13.0, SECONDARY);
        let footer = y + height - 64.0;
        if recovery.indexed {
            self.card(x + 20.0, footer, 102.0, 36.0, ControlId::Records, ButtonStyle::Quiet);
            self.center_text(x + 20.0, footer + 9.0, 102.0, "查看记录", 14.0, ACCENT);
        }
        if let Some((token, relative)) = &recovery.candidate {
            self.round(x + 28.0, y + 105.0, 502.0, 79.0, 10.0, BACKGROUND);
            self.bounded_text(x + 43.0, y + 118.0, relative, 16.0, TEXT, Some(367.0));
            self.bold();
            self.bounded_text(x + 43.0, y + 148.0, &recovery.original, 13.0, SECONDARY, Some(367.0));
            self.button(x + 424.0, y + 127.0, 96.0, "完整路径", ControlId::TrashShowFull(recovery.original.clone()), false);
            let id = ControlId::TrashRetry { token: token.clone(), relative: relative.clone() };
            self.button(x + 376.0, footer, 154.0, "放回这份原件", id, true);
        } else {
            self.text(x + 28.0, y + 106.0, "当前没有可放回的原件", 16.0, TEXT);
            self.button(x + 432.0, footer, 98.0, copy::CLOSE, ControlId::CancelDialog, false);
        }
        if let Some(warning) = &recovery.warning {
            self.bounded_text(x + 28.0, footer - 32.0, warning, 13.0, DELETE_TEXT, Some(502.0));
        }
    }

    #[allow(non_snake_case)]
    fn history(&mut self) {
        let width = 640.0_f64.min(self.metrics.width - 80.0);
        let entries = &self.shell.history.entries;
        let height = 202.0 + 64.0 * (entries.len().clamp(2, 5) as f64);
        let x = (self.metrics.width - width) / 2.0;
        let y = (self.metrics.height - height) / 2.0;
        let left = x + 24.0;
        let inner = width - 48.0;
        self.round(x, y, width, height, 20.0, SURFACE);
        self.icon(IconKind::Folder, x + 27.0, y + 29.0, 23.0, ACCENT);
        self.text(x + 59.0, y + 26.0, copy::HISTORY_TITLE, 21.0, TEXT);
        self.bold();
        self.card(x + width - 54.0, y + 25.0, 28.0, 28.0, ControlId::CancelDialog, ButtonStyle::Close);
        self.icon(IconKind::Close, x + width - 47.0, y + 32.0, 14.0, TEXT);
        self.bounded_text(left, y + 69.0, copy::HISTORY_DETAIL, 13.0, SECONDARY, Some(inner));
        let top = y + 96.0;
        let footer = y + height - 64.0;
        let rowHeight = 64.0;
        let visible = 5;
        self.list.scroll_limit = entries.len().saturating_sub(visible);
        let offset = self.shell.history.offset.min(self.list.scroll_limit);
        if entries.is_empty() {
            self.center_text(left, top + 40.0, inner, copy::HISTORY_EMPTY, 16.0, SECONDARY);
        }
        for (index, entry) in entries.iter().skip(offset).take(visible).enumerate() {
            let rowY = top + index as f64 * rowHeight;
            self.card(left, rowY, inner, rowHeight - 8.0, ControlId::HistoryEntry(entry.libraryId.clone()), ButtonStyle::Card);
            self.icon(IconKind::Folder, left + 14.0, rowY + 17.0, 20.0, ACCENT);
            self.bounded_text(left + 46.0, rowY + 7.0, &entry.name, 15.0, TEXT, Some(inner - 308.0));
            self.bold();
            let details = format!("{} · {}", copy::photo_count(entry.photoCount as usize), entry.savedLabel);
            self.bounded_text(left + inner - 260.0, rowY + 9.0, details, 12.0, SECONDARY, Some(180.0));
            self.bounded_text(left + 46.0, rowY + 31.0, pathTail(&entry.displayPath, 36), 12.0, SECONDARY, Some(inner - 126.0));
            self.button(left + inner - 70.0, rowY + 10.0, 60.0, copy::SHOW_FULL_PATH, ControlId::TrashShowFull(entry.displayPath.clone()), false);
        }
        self.bounded_text(left, footer - 26.0, copy::HISTORY_FOOTER, 12.0, SECONDARY, Some(inner));
        self.button(left, footer, 88.0, copy::CLOSE, ControlId::CancelDialog, false);
        if self.list.scroll_limit > 0 {
            self.button(left + 100.0, footer, 56.0, "上", ControlId::TrashScroll(-1), false);
            self.button(left + 164.0, footer, 56.0, "下", ControlId::TrashScroll(1), false);
        }
        if !entries.is_empty() {
            self.bounded_text(left + 236.0, footer + 9.0, format!("第 {}–{} 项，共 {} 个文件夹", offset + 1, (offset + visible).min(entries.len()), entries.len()), 13.0, SECONDARY, Some(inner - 236.0));
        }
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
                radius: 0.0,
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
