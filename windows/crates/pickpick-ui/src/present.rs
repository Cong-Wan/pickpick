// version: 1.0
// author: wilbur
// decription: 把会话画成矩形、文字和画布指令

//! 布局用 DIP。直方图用画布显示区域的左上角加 12，不跟窗口左上角，也不跟放大后的图像。

use pickpick_core::{AppRoute, GroupKind, GroupingSource};
use pickpick_rules::{
    library_content_width, library_sidebar_width, normal_card_columns, normal_card_height, similar_card_width,
    similar_collage_height,
};

use crate::canvas::{histogram_box, histogram_origin, placed_size, DisplaySource};
use crate::copy::{self, grouping_note};
use crate::pages::{self, PickPart, Surface};
use crate::session::{ControlId, Shell, TrashPhase};
use crate::theme::{Metrics, Srgb, ACCENT, BACKGROUND, CANVAS, DELETE, DIVIDER, KEEP, LIKE, SECONDARY, SELECTED, SURFACE, TEXT};

#[derive(Clone, Debug)]
pub struct RectCmd {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub color: Srgb,
}

#[derive(Clone, Debug)]
pub struct TextCmd {
    pub x: f64,
    pub y: f64,
    pub text: String,
    pub size: f32,
    pub color: Srgb,
}

#[derive(Clone, Debug)]
pub struct HitCmd {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub id: ControlId,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IconKind {
    Folder,
    Heart,
    Rotate,
    Trash,
}

#[derive(Clone, Debug)]
pub struct IconCmd {
    pub kind: IconKind,
    pub x: f64,
    pub y: f64,
    pub size: f64,
    pub color: Srgb,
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

#[derive(Clone, Debug)]
pub struct HistogramCmd {
    pub x: f64,
    pub y: f64,
    pub red: [f32; 64],
    pub green: [f32; 64],
    pub blue: [f32; 64],
}

#[derive(Clone, Debug)]
pub struct DisplayList {
    pub rects: Vec<RectCmd>,
    pub texts: Vec<TextCmd>,
    pub hits: Vec<HitCmd>,
    pub icons: Vec<IconCmd>,
    pub photos: Vec<PhotoCmd>,
    pub histograms: Vec<HistogramCmd>,
    pub holes: Vec<RectCmd>,
}

struct Pen<'a> {
    shell: &'a Shell,
    metrics: Metrics,
    list: DisplayList,
}

pub fn present(shell: &Shell, width: f64, height: f64) -> DisplayList {
    let metrics = Metrics::new(width, height);
    let mut pen = Pen {
        shell,
        metrics,
        list: DisplayList {
            rects: Vec::new(),
            texts: Vec::new(),
            hits: Vec::new(),
            icons: Vec::new(),
            photos: Vec::new(),
            histograms: Vec::new(),
            holes: Vec::new(),
        },
    };
    pen.fill(0.0, 0.0, width, height, BACKGROUND);
    for surface in pages::visible(shell) {
        match surface {
            Surface::Home => pen.home(),
            Surface::OpenMode => pen.open_mode(),
            Surface::Analysis => pen.analysis(),
            Surface::Preview => pen.preview(),
            Surface::DateGroups => pen.groups(),
            Surface::Pick(part) if pages::is_pick(surface) => pen.pick(part),
            Surface::Pick(_) => {}
            Surface::Trash(phase) => pen.trash(phase),
        }
    }
    if let Some(notice) = &shell.notice {
        pen.text(28.0, height - 36.0, notice.clone(), 13.0, DELETE);
    }
    pen.list
}

impl Pen<'_> {
    fn fill(&mut self, x: f64, y: f64, width: f64, height: f64, color: Srgb) {
        self.list.rects.push(RectCmd { x, y, width, height, color });
    }

    fn text(&mut self, x: f64, y: f64, text: impl Into<String>, size: f32, color: Srgb) {
        self.list.texts.push(TextCmd {
            x,
            y,
            text: text.into(),
            size,
            color,
        });
    }

    fn hit(&mut self, x: f64, y: f64, width: f64, height: f64, id: ControlId) {
        self.fill(x, y, width, height, SURFACE);
        self.list.hits.push(HitCmd { x, y, width, height, id });
    }

    fn button(&mut self, x: f64, y: f64, width: f64, label: &str, id: ControlId, prominent: bool) {
        self.fill(x, y, width, 36.0, if prominent { ACCENT } else { SURFACE });
        self.list.hits.push(HitCmd {
            x,
            y,
            width,
            height: 36.0,
            id,
        });
        self.text(x + 12.0, y + 9.0, label, 14.0, if prominent { SURFACE } else { TEXT });
    }

    fn icon(&mut self, kind: IconKind, x: f64, y: f64, color: Srgb) {
        self.list.icons.push(IconCmd {
            kind,
            x,
            y,
            size: 18.0,
            color,
        });
    }

    fn home(&mut self) {
        let width = self.metrics.width;
        self.fill(0.0, 0.0, width, self.metrics.header_height(), SURFACE);
        self.text(28.0, 18.0, copy::APP_NAME, 22.0, TEXT);
        self.icon(IconKind::Folder, 28.0, 46.0, ACCENT);
        if let Some(manifest) = &self.shell.manifest {
            let title = copy::resume_title(&manifest.name);
            self.button(width - 450.0, 12.0, 160.0, &title, ControlId::ResumeLibrary, false);
        }
        self.button(width - 120.0, 12.0, 92.0, copy::SHORTCUTS, ControlId::Help, false);
        let zone_y = if self.metrics.short() { 90.0 } else { 140.0 };
        self.fill(80.0, zone_y, width - 160.0, 220.0, SURFACE);
        self.text(120.0, zone_y + 36.0, copy::DROP_TITLE, 24.0, TEXT);
        self.text(120.0, zone_y + 74.0, copy::DROP_DETAIL, 14.0, SECONDARY);
        self.button(120.0, zone_y + 120.0, 180.0, copy::CHOOSE_FOLDER, ControlId::OpenFolder, true);
        self.text(310.0, zone_y + 128.0, "Ctrl O", 13.0, SURFACE);
        let mut card_x = 80.0;
        for album in crate::samples::albums() {
            self.hit(card_x, zone_y + 250.0, 220.0, 88.0, ControlId::Sample(album.id.to_string()));
            self.text(card_x + 16.0, zone_y + 268.0, album.name, 16.0, TEXT);
            self.text(
                card_x + 16.0,
                zone_y + 296.0,
                format!("{} · {} 天", copy::photo_count(album.count), album.days),
                13.0,
                SECONDARY,
            );
            card_x += 240.0;
        }
        let safety = if self.shell.is_sample() {
            copy::SAFETY_SAMPLE
        } else {
            copy::SAFETY_CONFIRMED
        };
        self.text(28.0, self.metrics.height - 64.0, safety, 12.0, SECONDARY);
        self.text(width - 120.0, self.metrics.height - 64.0, copy::VERSION, 12.0, SECONDARY);
    }

    fn open_mode(&mut self) {
        let manifest = self.shell.candidate.as_ref().or(self.shell.manifest.as_ref());
        self.fill(180.0, 120.0, self.metrics.width - 360.0, 360.0, SURFACE);
        self.text(210.0, 148.0, copy::MODE_TITLE, 22.0, TEXT);
        self.button(self.metrics.width - 250.0, 140.0, 72.0, copy::CLOSE, ControlId::CancelDialog, false);
        if let Some(manifest) = manifest {
            self.text(210.0, 190.0, manifest.name.clone(), 18.0, TEXT);
            self.text(210.0, 220.0, format!("·  {}", copy::photo_count(manifest.photos.len())), 14.0, SECONDARY);
            if !manifest.warnings.is_empty() {
                self.text(210.0, 246.0, format!("{} 项警告", manifest.warnings.len()), 13.0, DELETE);
            }
            if manifest.is_sample() {
                self.text(210.0, 270.0, copy::SAMPLE_GROUPING, 13.0, ACCENT);
            }
        }
        self.button(210.0, 310.0, 280.0, copy::PREVIEW_TITLE, ControlId::ChoosePreview, false);
        self.text(210.0, 352.0, copy::PREVIEW_DETAIL, 13.0, SECONDARY);
        self.button(520.0, 310.0, 280.0, copy::PICK_TITLE, ControlId::ChoosePick, true);
        self.text(520.0, 352.0, copy::PICK_DETAIL, 13.0, SECONDARY);
        self.text(210.0, 420.0, copy::MODE_NOTE, 12.0, SECONDARY);
    }

    fn analysis(&mut self) {
        self.text(48.0, 48.0, copy::ANALYSIS_TITLE, 22.0, TEXT);
        if let Some(manifest) = &self.shell.manifest {
            self.text(48.0, 84.0, format!("{} · {}", manifest.name, copy::photo_count(manifest.photos.len())), 14.0, SECONDARY);
        }
        if let Some(failure) = &self.shell.failure {
            self.text(48.0, 140.0, copy::ANALYSIS_FAILED, 20.0, DELETE);
            self.text(48.0, 176.0, failure.message.clone(), 14.0, TEXT);
            self.button(48.0, 240.0, 96.0, copy::BACK, ControlId::Back, false);
            if failure.input_changed {
                self.button(160.0, 240.0, 120.0, copy::REIMPORT, ControlId::Reimport, false);
            }
            self.button(300.0, 240.0, 96.0, copy::RETRY, ControlId::RetryAnalysis, true);
            self.text(48.0, 300.0, "已比较 —", 13.0, SECONDARY);
            return;
        }
        self.text(48.0, 140.0, format!("日期 {}", self.shell.analysis_days), 14.0, TEXT);
        self.text(48.0, 168.0, format!("已提取特征 {}", self.shell.analysis_photos), 14.0, TEXT);
        self.text(48.0, 196.0, format!("照片对 {}", self.shell.analysis_pairs), 14.0, TEXT);
        self.text(48.0, 224.0, format!("已比较 {}", self.shell.analysis_compared), 14.0, TEXT);
        self.button(48.0, 280.0, 120.0, copy::CANCEL_ANALYSIS, ControlId::CancelAnalysis, false);
    }

    fn preview(&mut self) {
        self.chrome(true);
        let canvas = self.canvas_rect(1);
        self.draw_canvas(canvas, 0, false);
        self.text(canvas.0 + 16.0, canvas.1 + canvas.3 - 28.0, self.source_label(0), 12.0, SECONDARY);
        let ids = self.shell.shown_preview_ids();
        let label = if ids.is_empty() && self.shell.viewer.favorites_only {
            copy::FAVORITES_EMPTY.to_string()
        } else {
            format!("{} / {}", self.shell.viewer.index.unwrap_or(0) + 1, ids.len().max(1))
        };
        self.text(canvas.0 + 16.0, canvas.1 + 16.0, label, 13.0, TEXT);
        if ids.is_empty() && self.shell.viewer.favorites_only {
            self.button(canvas.0 + 16.0, canvas.1 + 48.0, 140.0, copy::SHOW_ALL, ControlId::ShowAllPhotos, false);
        }
        let y = self.metrics.height - 52.0;
        self.button(24.0, y, 88.0, "上一张", ControlId::MovePhoto(-1), false);
        self.button(120.0, y, 88.0, "下一张", ControlId::MovePhoto(1), false);
        let like = self
            .shell
            .viewer
            .photo_id
            .as_ref()
            .map(|id| self.shell.reviews.photo(id).liked)
            .unwrap_or(false);
        self.icon(IconKind::Heart, 230.0, y + 8.0, if like { LIKE } else { SECONDARY });
        self.button(254.0, y, 88.0, if like { "已喜欢" } else { "喜欢" }, ControlId::ToggleLike, false);
        self.button(360.0, y, 110.0, "只看喜欢", ControlId::ToggleFavorites, false);
        self.zoom_tools(490.0, y);
    }

    fn groups(&mut self) {
        self.chrome(false);
        let narrow = self.metrics.narrow();
        let sidebar = library_sidebar_width(narrow);
        self.fill(0.0, self.metrics.header_height(), sidebar, self.metrics.height, SURFACE);
        self.text(16.0, self.metrics.header_height() + 16.0, copy::DATES, 14.0, TEXT);
        let mut y = self.metrics.header_height() + 48.0;
        if let Some(snapshot) = &self.shell.snapshot {
            self.text(16.0, y, format!("{} 天", snapshot.days.len()), 12.0, SECONDARY);
            y += 28.0;
            for day in &snapshot.days {
                let selected = self.shell.selected_day.as_deref() == Some(day.day_key.as_str());
                self.fill(8.0, y, sidebar - 16.0, 44.0, if selected { SELECTED } else { SURFACE });
                self.list.hits.push(HitCmd {
                    x: 8.0,
                    y,
                    width: sidebar - 16.0,
                    height: 44.0,
                    id: ControlId::SelectDay(day.day_key.clone()),
                });
                self.text(16.0, y + 12.0, copy::day_heading(&day.day_key), 14.0, TEXT);
                y += 48.0;
            }
            let content_x = sidebar + 24.0;
            let content_w = library_content_width(self.metrics.width);
            if let Some(day) = snapshot.days.iter().find(|day| Some(&day.day_key) == self.shell.selected_day.as_ref()) {
                let ids: Vec<String> = day.ordered_ids.clone();
                let counts = self.shell.reviews.counts(&ids);
                self.text(content_x, self.metrics.header_height() + 16.0, copy::day_heading(&day.day_key), 20.0, TEXT);
                self.text(
                    content_x,
                    self.metrics.header_height() + 46.0,
                    format!("保留 {}    喜欢 {}    待删除 {}", counts.kept, counts.liked, counts.deleted),
                    13.0,
                    SECONDARY,
                );
                let note = grouping_note(
                    snapshot.source == GroupingSource::Sample,
                    snapshot.source == GroupingSource::DateOnly,
                    &day.day_key,
                );
                self.text(content_x, self.metrics.header_height() + 68.0, note, 13.0, ACCENT);
                let trash_label = if self.shell.is_sample() {
                    format!("待删除 {} · 示例仅演示标记", counts.deleted)
                } else {
                    format!("待删除 {}", counts.deleted)
                };
                self.button(content_x + content_w - 220.0, self.metrics.header_height() + 16.0, 210.0, &trash_label, ControlId::TrashOpen, false);
                if self.shell.is_sample() {
                    self.text(content_x, self.metrics.header_height() + 92.0, copy::SAMPLE_TRASH_DISABLED, 12.0, SECONDARY);
                }
                let mut card_y = self.metrics.header_height() + 120.0;
                if let Some(normal) = &day.normal_group {
                    let height = normal_card_height(self.metrics.height);
                    let columns = normal_card_columns(content_w, normal.member_ids.len());
                    self.text(
                        content_x,
                        card_y,
                        format!(
                            "{} · {} 张 · {} 列",
                            pages::group_kind_label(GroupKind::Normal),
                            normal.member_ids.len(),
                            columns
                        ),
                        14.0,
                        TEXT,
                    );
                    self.hit(content_x, card_y + 24.0, content_w, height, ControlId::OpenGroup(normal.group_id.clone()));
                    card_y += height + 48.0;
                }
                if !day.similar_groups.is_empty() {
                    let card_w = similar_card_width(content_w, day.similar_groups.len(), narrow);
                    let collage = similar_collage_height(self.metrics.height);
                    self.text(content_x, card_y, format!("{} · {} 组", copy::SIMILAR_PHOTOS, day.similar_groups.len()), 14.0, TEXT);
                    let mut x = content_x;
                    for (index, group) in day.similar_groups.iter().enumerate() {
                        self.hit(x, card_y + 24.0, card_w, collage, ControlId::OpenGroup(group.group_id.clone()));
                        self.text(x + 8.0, card_y + 32.0, format!("相似组 {:02}", index + 1), 13.0, TEXT);
                        x += card_w + 18.0;
                    }
                }
            }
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

    fn single(&mut self) {
        self.review_chrome(false);
        let canvas = self.canvas_rect(1);
        self.draw_canvas(canvas, 0, false);
        let y = self.metrics.height - 52.0;
        self.button(24.0, y, 140.0, copy::MARK_DELETE, ControlId::Decide(pickpick_rules::ReviewKeyDecision::Delete), false);
        self.icon(IconKind::Trash, 28.0, y + 8.0, DELETE);
        self.button(176.0, y, 140.0, copy::LIKE_AND_KEEP, ControlId::Decide(pickpick_rules::ReviewKeyDecision::LikeAndKeep), false);
        self.icon(IconKind::Heart, 180.0, y + 8.0, LIKE);
        self.button(328.0, y, 100.0, copy::KEEP, ControlId::Decide(pickpick_rules::ReviewKeyDecision::Keep), true);
        self.text(24.0, y - 28.0, copy::MARK_DOES_NOT_MOVE, 12.0, SECONDARY);
        self.zoom_tools(460.0, y);
    }

    fn compare(&mut self) {
        self.review_chrome(true);
        let canvas = self.canvas_rect(2);
        let gap = 8.0;
        let half = (canvas.2 - gap) / 2.0;
        self.draw_canvas((canvas.0, canvas.1, half, canvas.3), 0, true);
        self.draw_canvas((canvas.0 + half + gap, canvas.1, half, canvas.3), 1, true);
        let y = self.metrics.height - 52.0;
        self.button(24.0, y, 110.0, copy::KEEP_LEFT, ControlId::Decide(pickpick_rules::ReviewKeyDecision::KeepLeft), false);
        self.button(144.0, y, 120.0, copy::KEEP_BOTH, ControlId::Decide(pickpick_rules::ReviewKeyDecision::KeepBoth), true);
        self.button(274.0, y, 180.0, copy::DELETE_BOTH, ControlId::Decide(pickpick_rules::ReviewKeyDecision::DeleteBoth), false);
        self.button(464.0, y, 110.0, copy::KEEP_RIGHT, ControlId::Decide(pickpick_rules::ReviewKeyDecision::KeepRight), false);
        self.text(24.0, y - 28.0, copy::MARK_DOES_NOT_MOVE, 12.0, SECONDARY);
        self.zoom_tools(590.0, y);
    }

    fn buffer(&mut self) {
        self.fill(0.0, 0.0, self.metrics.width, self.metrics.height, BACKGROUND);
        self.list.hits.push(HitCmd {
            x: 0.0,
            y: 0.0,
            width: self.metrics.width,
            height: self.metrics.height,
            id: ControlId::Back,
        });
        self.text(80.0, 180.0, copy::BUFFER_DONE, 28.0, TEXT);
        if self.shell.show_auto_kept {
            let name = self.shell.auto_kept_name.as_deref().unwrap_or("");
            self.text(80.0, 224.0, format!("{} {name}", copy::AUTO_KEPT_PREFIX), 16.0, KEEP);
        }
        self.text(80.0, 268.0, format!("按 Ctrl Z {}", copy::BUFFER_HINT), 14.0, SECONDARY);
        self.button(80.0, 320.0, 120.0, copy::RETURN_GROUPS, ControlId::Back, false);
    }

    fn template(&mut self) {
        self.fill(220.0, 160.0, self.metrics.width - 440.0, 240.0, SURFACE);
        self.text(248.0, 188.0, copy::TEMPLATE_TITLE, 20.0, TEXT);
        self.text(248.0, 224.0, copy::TEMPLATE_DETAIL, 14.0, SECONDARY);
        self.button(248.0, 280.0, 160.0, "左侧", ControlId::Template(pickpick_rules::TemplateSide::Left), false);
        self.button(428.0, 280.0, 160.0, "右侧", ControlId::Template(pickpick_rules::TemplateSide::Right), true);
        self.button(608.0, 280.0, 96.0, copy::CLOSE, ControlId::CancelDialog, false);
    }

    fn shortcuts(&mut self) {
        self.fill(160.0, 40.0, (self.metrics.width - 320.0).min(640.0), self.metrics.height - 80.0, SURFACE);
        self.text(188.0, 64.0, copy::SHORTCUTS_TITLE, 21.0, TEXT);
        self.button(self.metrics.width.min(760.0) - 40.0, 56.0, 72.0, copy::CLOSE, ControlId::CancelDialog, false);
        let lines = [
            "通用",
            "选择文件夹    Ctrl O",
            "快捷键与手势    ?",
            "返回或关闭    Esc",
            "扫描、复核或分析期间取消    Esc",
            "放大 / 缩小 / 适应窗口    +  −  R",
            "旋转 90° 用工具栏按钮，放大后拖拽平移",
            "预览",
            "上一张 / 下一张    ←  →",
            "切换喜欢 · 画布双击    空格",
            "正常组",
            "标记待删除    ←  A",
            "保留    →  D",
            "喜欢并保留 · 画布双击    空格",
            "相似组",
            "保留左侧 / 保留右侧    ←  →",
            "两张都保留    空格",
            "两张都标记待删除    ⌫  Delete",
            "单侧标记待删除等于保留另一侧",
            "撤回",
            "撤回上一步（挑选与缓冲页，有历史时）    Ctrl Z",
            "模板窗口选择左侧 / 右侧    ←  →",
            "模板窗口取消    Esc",
            "缓冲页点击空白、按其他普通按键返回分组",
        ];
        let mut y = 108.0;
        for line in lines {
            let color = if matches!(line, "通用" | "预览" | "正常组" | "相似组" | "撤回") {
                ACCENT
            } else {
                TEXT
            };
            self.text(188.0, y, line, 13.0, color);
            y += 22.0;
        }
        self.text(188.0, y + 8.0, copy::HELP_GESTURE, 12.0, SECONDARY);
        self.text(188.0, y + 48.0, copy::HELP_CASE, 12.0, SECONDARY);
    }

    fn trash(&mut self, phase: TrashPhase) {
        self.fill(120.0, 60.0, self.metrics.width - 240.0, self.metrics.height - 120.0, SURFACE);
        let title = match phase {
            TrashPhase::Manifest => copy::TRASH_TITLE,
            TrashPhase::Confirm => copy::TRASH_CONFIRM_TITLE,
            TrashPhase::Executing => copy::TRASH_PROGRESS,
            TrashPhase::Result => copy::TRASH_RESULT_TITLE,
        };
        self.text(148.0, 84.0, title, 20.0, TEXT);
        match phase {
            TrashPhase::Manifest => {
                self.text(148.0, 120.0, copy::TRASH_RULE, 13.0, SECONDARY);
                let rows = self.shell.trash.as_ref().map(|trash| trash.rows.clone()).unwrap_or_default();
                if rows.is_empty() {
                    self.text(148.0, 160.0, copy::TRASH_EMPTY, 14.0, TEXT);
                }
                let mut y = 160.0;
                for row in &rows {
                    let label = if row.conflict {
                        format!("{} · {} · {}", row.display_name, row.group_title, copy::TRASH_CONFLICT)
                    } else if row.residual {
                        format!("{} · {}", row.display_name, copy::TRASH_RESIDUAL)
                    } else {
                        format!("{} · {} · {} 个文件", row.display_name, row.group_title, row.file_count)
                    };
                    self.button(148.0, y, 420.0, &label, ControlId::TrashToggle(row.photo_id.clone()), false);
                    self.button(580.0, y, 140.0, copy::TRASH_CLEAR, ControlId::TrashClear(row.photo_id.clone()), false);
                    y += 44.0;
                }
                let (photos, files) = trash_counts(self.shell);
                self.text(148.0, self.metrics.height - 150.0, copy::selected_trash(photos, files), 14.0, TEXT);
                self.button(148.0, self.metrics.height - 110.0, 88.0, copy::CANCEL, ControlId::CancelDialog, false);
                self.button(248.0, self.metrics.height - 110.0, 140.0, copy::TRASH_CLEAR, ControlId::TrashClearSelected, false);
                self.button(400.0, self.metrics.height - 110.0, 180.0, "核对移入废纸篓…", ControlId::TrashConfirmRequest, true);
            }
            TrashPhase::Confirm => {
                let (photos, files) = trash_counts(self.shell);
                self.text(148.0, 140.0, copy::selected_trash(photos, files), 16.0, TEXT);
                self.text(148.0, 176.0, copy::TRASH_CONFIRM_NOTE, 13.0, SECONDARY);
                if !self.shell.can_recycle() {
                    self.text(148.0, 230.0, copy::TRASH_DISABLED_MOVE, 13.0, DELETE);
                }
                self.button(148.0, 280.0, 88.0, copy::CANCEL, ControlId::Back, false);
                self.button(248.0, 280.0, 240.0, &copy::move_files(files), ControlId::TrashExecute, true);
            }
            TrashPhase::Executing => {
                self.text(148.0, 150.0, "正在后台串行处理", 14.0, SECONDARY);
            }
            TrashPhase::Result => {
                let lines = self
                    .shell
                    .trash
                    .as_ref()
                    .map(|trash| trash.result_lines.clone())
                    .unwrap_or_default();
                let restore_lines = self
                    .shell
                    .trash
                    .as_ref()
                    .map(|trash| trash.restore_lines.clone())
                    .unwrap_or_default();
                if lines.is_empty() {
                    self.text(148.0, 130.0, copy::TRASH_MOVED_SECTION, 16.0, TEXT);
                    self.text(148.0, 160.0, copy::TRASH_NONE_MOVED, 14.0, SECONDARY);
                    self.text(148.0, 196.0, copy::TRASH_NOTHING_MOVED, 14.0, TEXT);
                } else {
                    let mut y = 120.0;
                    for line in lines.iter().take(6) {
                        self.text(148.0, y, line, 13.0, TEXT);
                        y += 20.0;
                    }
                    for line in restore_lines.iter().take(4) {
                        self.text(148.0, y, line, 13.0, SECONDARY);
                        y += 20.0;
                    }
                }
                self.button(148.0, self.metrics.height - 160.0, 120.0, copy::TRASH_RESTORE, ControlId::TrashRestore, false);
                self.button(280.0, self.metrics.height - 160.0, 96.0, copy::TRASH_DONE, ControlId::TrashDismiss, true);
            }
        }
    }

    fn chrome(&mut self, preview: bool) {
        let width = self.metrics.width;
        self.fill(0.0, 0.0, width, self.metrics.header_height(), SURFACE);
        self.fill(0.0, self.metrics.header_height() - 1.0, width, 1.0, DIVIDER);
        self.button(12.0, 12.0, 96.0, copy::RETURN_HOME, ControlId::Back, false);
        if let Some(manifest) = &self.shell.manifest {
            self.text(120.0, 20.0, format!("{} · {}", manifest.name, copy::photo_count(manifest.photos.len())), 14.0, TEXT);
        }
        let pick_x = width - 360.0;
        self.button(pick_x, 12.0, 110.0, copy::PREVIEW_TITLE, ControlId::SwitchPreview, preview);
        self.button(pick_x + 120.0, 12.0, 110.0, copy::PICK_TITLE, ControlId::SwitchPick, !preview);
        self.button(width - 110.0, 12.0, 90.0, copy::SHORTCUTS, ControlId::Help, false);
    }

    fn review_chrome(&mut self, comparing: bool) {
        self.chrome(false);
        self.button(12.0, self.metrics.header_height() + 8.0, 110.0, copy::RETURN_GROUPS, ControlId::Back, false);
        if let Some(group) = self.shell.current_group() {
            let title = if comparing {
                "相似组".to_string()
            } else if group.kind == GroupKind::Normal {
                copy::NORMAL_PHOTOS.to_string()
            } else {
                "相似组".to_string()
            };
            let counts = self.shell.reviews.counts(&group.member_ids);
            self.text(140.0, self.metrics.header_height() + 16.0, format!("{title}    保留 {}  喜欢 {}  待删除 {}", counts.kept, counts.liked, counts.deleted), 14.0, TEXT);
            if self.shell.can_undo_public() {
                self.button(self.metrics.width - 140.0, self.metrics.header_height() + 8.0, 88.0, "撤回", ControlId::Undo, false);
            }
        }
        let day = self.shell.selected_day.as_deref().unwrap_or("");
        self.text(140.0, self.metrics.header_height() + 40.0, copy::day_heading(day), 12.0, SECONDARY);
    }

    fn zoom_tools(&mut self, x: f64, y: f64) {
        self.button(x, y, 48.0, "−", ControlId::ZoomOut, false);
        let label = if (self.shell.canvas.zoom - 1.0).abs() < 0.001 {
            copy::FIT.to_string()
        } else {
            format!("{:.1}", self.shell.canvas.zoom)
        };
        self.button(x + 56.0, y, 72.0, &label, ControlId::Fit, false);
        self.button(x + 136.0, y, 48.0, "+", ControlId::ZoomIn, false);
        self.icon(IconKind::Rotate, x + 196.0, y + 8.0, TEXT);
        self.button(x + 220.0, y, 72.0, "旋转", ControlId::Rotate, false);
        self.button(x + 300.0, y, 72.0, "JPG", ControlId::SetSource(DisplaySource::Jpeg), false);
        self.button(x + 380.0, y, 72.0, "RAW", ControlId::SetSource(DisplaySource::Raw), false);
    }

    fn canvas_rect(&self, panes: usize) -> (f64, f64, f64, f64) {
        let top = self.metrics.header_height() + if panes == 1 && self.shell.route == AppRoute::Preview { 8.0 } else { 56.0 };
        let bottom = 64.0;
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
        if let Some(message) = &texture.failure {
            self.text(rect.0 + 24.0, rect.1 + rect.3 / 2.0, message.clone(), 13.0, SECONDARY);
            self.text(rect.0 + 24.0, rect.1 + rect.3 / 2.0 + 24.0, "重试", 13.0, ACCENT);
        }
        if let Some(histogram) = &texture.histogram {
            let (x, y) = histogram_origin(rect.0, rect.1);
            let (box_w, box_h) = histogram_box();
            self.fill(x, y, box_w, box_h, Srgb::rgb(0x101820).with_alpha(180));
            self.list.histograms.push(HistogramCmd {
                x,
                y,
                red: sample_curve(&histogram.red),
                green: sample_curve(&histogram.green),
                blue: sample_curve(&histogram.blue),
            });
        }
    }

    fn source_label(&self, slot: usize) -> String {
        let key = self.shell.slots[slot].key.as_ref();
        let name = key
            .and_then(|item| self.shell.photo(&item.photo_id))
            .map(|photo| photo.display_name.clone())
            .unwrap_or_default();
        let source = key.map(|item| item.source).unwrap_or(DisplaySource::Jpeg);
        let state = if self.shell.slots[slot].failure.is_some() {
            "失败"
        } else if self.shell.slots[slot].rgba.is_some() {
            if self.shell.photo(key.map(|item| item.photo_id.as_str()).unwrap_or("")).and_then(|photo| photo.sample.as_ref()).is_some() {
                "示例主图"
            } else {
                "JPG 主图"
            }
        } else {
            "等待载入原图"
        };
        let mark = match source {
            DisplaySource::Jpeg => "JPG",
            DisplaySource::Raw => "RAW",
        };
        format!("{name} · {mark} · {state}")
    }
}

fn sample_curve(values: &[f32; 256]) -> [f32; 64] {
    let mut curve = [0.0; 64];
    for (index, slot) in curve.iter_mut().enumerate() {
        let start = index * 4;
        *slot = values[start..start + 4].iter().sum::<f32>() / 4.0;
    }
    curve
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
    fn home_uses_mac_copy_and_three_samples() {
        let shell = Shell::new();
        let list = present(&shell, 1360.0, 860.0);
        let joined = list.texts.iter().map(|text| text.text.as_str()).collect::<Vec<_>>().join("\n");
        assert!(joined.contains("将照片文件夹拖到这里"));
        assert!(joined.contains("山野之行"));
        assert!(joined.contains("东京街头"));
        assert!(joined.contains("海岸漫游"));
        assert!(joined.contains("选择文件夹"));
        assert!(joined.contains(copy::SAFETY_CONFIRMED));
        assert!(list.icons.iter().any(|icon| icon.kind == IconKind::Folder));
    }
}
