// version: 1.1
// author: wilbur
// decription: 首页分析历史入口、打开方式、分析进度和图库导航

use super::*;

impl Pen<'_> {
    pub(super) fn icon(&mut self, kind: IconKind, x: f64, y: f64, size: f64, color: Srgb) {
        self.list.icons.push(IconCmd { kind, x, y, size, color, overlay: self.overlay });
    }

    fn label(&mut self) -> &mut TextCmd {
        let labels = if self.overlay { &mut self.list.overlay_texts } else { &mut self.list.texts };
        labels.last_mut().expect("label")
    }

    pub(super) fn bold(&mut self) { self.label().bold = true; }

    pub(super) fn suffix(&mut self, text: String, size: f32) { self.label().suffix = Some((text, size)); }

    fn brand(&mut self) -> f64 {
        let height = if self.metrics.short() { 54.0 } else { 64.0 };
        let left = if self.metrics.narrow() { 15.0 } else { 28.0 };
        self.fill(0.0, 0.0, self.metrics.width, height, SURFACE);
        self.fill(0.0, height - 1.0, self.metrics.width, 1.0, DIVIDER);
        self.icon(IconKind::Brand, left, (height - 33.0) / 2.0, 33.0, ACCENT);
        self.text(left + 42.0, (height - 28.0) / 2.0, copy::APP_NAME, 22.0, Srgb::rgb(0x333333));
        self.bold();
        height
    }

    fn help(&mut self, height: f64, margin: f64) {
        let x = self.metrics.width - margin - 78.0;
        let y = height / 2.0;
        let color = Srgb::rgb(0x4B5360);
        self.card(x - 10.0, y - 17.0, 96.0, 34.0, ControlId::Help, ButtonStyle::Quiet);
        self.icon(IconKind::Keyboard, x, y - 12.0, 25.0, color);
        self.text(x + 34.0, y - 9.0, copy::SHORTCUTS, 13.0, color);
    }

    pub(super) fn home(&mut self) {
        let (width, height) = (self.metrics.width, self.metrics.height);
        let short = self.metrics.short();
        let margin = if self.metrics.narrow() { 15.0 } else { 28.0 };
        let header = self.brand();
        self.help(header, margin);
        if let Some(manifest) = &self.shell.manifest {
            let x = width - margin - 400.0;
            self.card(x, header / 2.0 - 17.0, 290.0, 34.0, ControlId::ResumeLibrary, ButtonStyle::Quiet);
            self.icon(IconKind::Folder, x + 10.0, header / 2.0 - 9.0, 18.0, SECONDARY);
            self.bounded_text(x + 38.0, header / 2.0 - 9.0, copy::resume_title(&manifest.name), 13.0, TEXT, Some(240.0));
        }
        let footer = if short { 43.0 } else { 62.0 };
        let w = (width - 60.0).min(940.0);
        let h = if short { 320.0 } else { (height * 0.465).clamp(360.0, 450.0) };
        let x = (width - w) / 2.0;
        let y = (height + header - footer - h + if short { 2.0 } else { 16.0 }) / 2.0;
        let center = width / 2.0;
        self.card(x, y, w, h, ControlId::OpenFolder, ButtonStyle::DropZone);
        let art = (height * 0.183).clamp(138.0, 174.0);
        let title = (height * 0.03).clamp(23.0, 28.0);
        let button = if short { 42.0 } else { 45.0 };
        let gap = if short { 20.0 } else { 26.0 };
        let stack = art * 0.82 + gap + title * 1.25 + 27.0 + gap + button;
        let top = y + (h - stack) / 2.0 + 1.0;
        self.icon(IconKind::Prints, center - art / 2.0, top, art, ACCENT);
        let baseline = top + art * 0.82 + gap;
        self.center_text(x, baseline, w, copy::DROP_TITLE, title as f32, TEXT);
        self.bold();
        self.center_text(x, baseline + title * 1.25 + 8.0, w, copy::DROP_DETAIL, 14.0, SECONDARY);
        let by = top + stack - button;
        self.card(center - 106.0, by, 212.0, button, ControlId::OpenFolder, ButtonStyle::Folder);
        self.icon(IconKind::Folder, center - 84.0, by + button / 2.0 - 11.0, 22.0, SURFACE);
        self.text(center - 52.0, by + button / 2.0 - 10.0, copy::CHOOSE_FOLDER, 15.0, SURFACE);
        self.bold();
        self.icon(IconKind::Key, center + 37.0, by + button / 2.0 - 10.0, 52.0, SURFACE);
        self.center_text(center + 37.0, by + button / 2.0 - 8.0, 52.0, "Ctrl+O", 12.0, SURFACE);
        let foot = height - footer / 2.0 - 14.0;
        self.icon(IconKind::Shield, margin, foot, 16.0, SECONDARY);
        let safety = if self.shell.is_sample() { copy::SAMPLE_MARK_ONLY } else { copy::SAFETY_CONFIRMED };
        self.text(margin + 23.0, foot, safety, 12.0, SECONDARY);
        let right = width - margin;
        self.card(right - 286.0, foot - 9.0, 96.0, 34.0, ControlId::HistoryOpen, ButtonStyle::Quiet);
        self.center_text(right - 286.0, foot, 96.0, copy::historyEntryLabel(self.shell.history.entries.len()), 12.0, SECONDARY);
        self.fill(right - 182.0, foot + 2.0, 1.0, 12.0, DIVIDER);
        self.card(right - 175.0, foot - 9.0, 78.0, 34.0, ControlId::Recovery, ButtonStyle::Quiet);
        self.center_text(right - 175.0, foot, 78.0, "原件恢复", 12.0, SECONDARY);
        self.fill(right - 89.0, foot + 2.0, 1.0, 12.0, DIVIDER);
        self.center_text(right - 78.0, foot, 80.0, copy::version(), 12.0, SECONDARY);
    }

    pub(super) fn mode(&mut self) {
        let manifest = self.shell.candidate.as_ref().or(self.shell.manifest.as_ref());
        let warnings = manifest.map(|m| m.warnings.as_slice()).unwrap_or_default();
        let height = 341.0 + if warnings.is_empty() { 0.0 } else { 166.0 };
        let x = (self.metrics.width - 474.0) / 2.0;
        let y = (self.metrics.height - height) / 2.0;
        self.round(x, y, 474.0, height, 20.0, SURFACE);
        self.text(x + 26.0, y + 27.0, copy::MODE_TITLE, 21.0, TEXT);
        self.bold();
        self.card(x + 424.0, y + 26.0, 28.0, 28.0, ControlId::CancelDialog, ButtonStyle::Close);
        self.icon(IconKind::Close, x + 431.0, y + 33.0, 14.0, TEXT);
        if let Some(manifest) = manifest {
            self.icon(IconKind::Folder, x + 27.0, y + 66.0, 18.0, SECONDARY);
            self.bounded_text(x + 54.0, y + 66.0, &manifest.name, 13.0, SECONDARY, Some(266.0));
            self.suffix(format!("·  {}", copy::photo_count(manifest.photos.len())), 13.0);
            if manifest.is_sample() { self.text(x + 26.0, y + 84.0, copy::SAMPLE_GROUPING, 12.0, ACCENT); }
        }
        let mut top = y + 107.0;
        if !warnings.is_empty() {
            self.round(x + 26.0, top, 422.0, 148.0, 10.0, BACKGROUND);
            self.text(x + 38.0, top + 8.0, format!("{} 项导入警告 · 滚动查看", warnings.len()), 13.0, DELETE_TEXT);
            let lines = warnings.iter().map(|warning| format!("{}  ·  {}", warning.name, warning.reason)).collect::<Vec<_>>();
            self.scroll_lines(x + 38.0, top + 32.0, 398.0, top + 142.0, self.shell.mode_offset, &lines);
            top += 166.0;
        }
        for (symbol, title, detail, id) in [
            (IconKind::Eye, copy::PREVIEW_TITLE, copy::PREVIEW_DETAIL, ControlId::ChoosePreview),
            (IconKind::List, copy::PICK_TITLE, copy::PICK_DETAIL, ControlId::ChoosePick),
        ] {
            self.card(x + 26.0, top, 422.0, 78.0, id, if self.shell.busy { ButtonStyle::Disabled } else { ButtonStyle::Card });
            self.icon(symbol, x + 44.0, top + 18.0, 42.0, ACCENT);
            self.text(x + 102.0, top + 18.0, title, 16.0, TEXT);
            self.bold();
            self.bounded_text(x + 102.0, top + 43.0, detail, 12.0, SECONDARY, Some(306.0));
            self.icon(IconKind::Next, x + 416.0, top + 31.0, 16.0, SECONDARY);
            top += 90.0;
        }
        self.icon(IconKind::Info, x + 26.0, top + 11.0, 16.0, SECONDARY);
        let note = if self.shell.candidate.as_ref().or(self.shell.manifest.as_ref()).is_some_and(|album| album.is_sample()) {
            "示例图库的挑选结果仅在当前会话内保留。"
        } else {
            copy::MODE_NOTE
        };
        self.bounded_text(x + 50.0, top + 9.0, note, 12.0, SECONDARY, Some(399.0));
    }

    pub(super) fn analysis(&mut self) {
        let header = self.brand();
        let middle = (self.metrics.height + header) / 2.0;
        if let Some(failure) = &self.shell.failure {
            let width = 600.0_f64.min(self.metrics.width - 80.0);
            let x = (self.metrics.width - width) / 2.0;
            let y = middle - 210.0;
            let title = if self.shell.stale_notice().is_some() { "图库已暂停，等待磁盘核对" } else { copy::ANALYSIS_FAILED };
            self.center_text(x, y + 20.0, width, title, 22.0, DELETE_TEXT);
            self.bold();
            if let Some(manifest) = &self.shell.manifest { self.center_text(x, y + 62.0, width, manifest.name.clone(), 14.0, SECONDARY); }
            self.round(x, y + 96.0, width, 190.0, 12.0, SURFACE);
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
        let x = (self.metrics.width - 380.0) / 2.0;
        let compared = self.shell.analysis_pairs > 0 || self.shell.analysis_compared > 0 || self.shell.skipped > 0;
        let extra = if self.shell.skipped > 0 { 26.0 } else if !compared { -40.0 } else { 0.0 };
        let y = middle - 166.0 - extra / 2.0;
        self.icon(IconKind::Stack, x + 167.0, y, 46.0, ACCENT);
        self.center_text(x, y + 68.0, 380.0, copy::ANALYSIS_TITLE, 22.0, TEXT);
        self.bold();
        let Some(manifest) = &self.shell.manifest else { return; };
        let total = manifest.photos.len();
        self.center_text(x, y + 100.0, 380.0, format!("{} · {}", manifest.name, copy::photo_count(total)), 14.0, SECONDARY);
        for (top, name, done, count) in [
            (y + 145.0, "提取特征", self.shell.analysis_photos, total as u64),
            (y + 185.0, "候选精比较", self.shell.analysis_compared, self.shell.analysis_pairs),
        ] {
            if count == 0 && !compared { continue; }
            let label = if count == 0 { format!("{name} 已比较 {done} 对") } else { format!("{name} {done} / {count}") };
            self.text(x, top, label, 13.0, TEXT);
            let fraction = (done as f64 / count.max(1) as f64).clamp(0.0, 1.0);
            if count != 0 {
                self.center_text(x + 339.0, top, 44.0, format!("{:.0}%", fraction * 100.0), 13.0, SECONDARY);
                self.round(x, top + 22.0, 380.0, 4.0, 2.0, DIVIDER);
                if done > 0 { self.round(x, top + 22.0, 380.0 * fraction, 4.0, 2.0, ACCENT); }
            }
        }
        if self.shell.skipped > 0 { self.text(x, y + 225.0, format!("跳过照片对 {}", self.shell.skipped), 13.0, TEXT); }
        let y = y + extra;
        let days = if self.shell.batches > 0 { format!("已完成分组 {} / {} 天", self.shell.analysis_days, self.shell.batches) } else { "正在按拍摄日期分组".into() };
        self.text(x, y + 225.0, days, 13.0, TEXT);
        let seconds = self.shell.analysis_elapsed();
        if seconds > 0 {
            let elapsed = if seconds < 60 { format!("{seconds} 秒") } else { format!("{} 分 {:02} 秒", seconds / 60, seconds % 60) };
            self.text(x, y + 255.0, format!("本阶段已用 {elapsed}"), 12.0, SECONDARY);
        }
        self.card(x + 144.0, y + 296.0, 92.0, 38.0, ControlId::CancelAnalysis, ButtonStyle::Standard);
        self.center_text(x + 144.0, y + 306.0, 92.0, copy::CANCEL_ANALYSIS, 14.0, TEXT);
    }

    pub(super) fn chrome(&mut self, preview: bool) {
        let width = self.metrics.width;
        let h = self.metrics.header_height();
        let left = if self.metrics.narrow() { 15.0 } else { 20.0 };
        self.fill(0.0, 0.0, width, h, SURFACE);
        self.fill(0.0, h - 1.0, width, 1.0, DIVIDER);
        self.card(left - 8.0, h / 2.0 - 17.0, 34.0, 34.0, ControlId::Back, ButtonStyle::Quiet);
        self.icon(IconKind::Back, left, h / 2.0 - 9.0, 18.0, SECONDARY);
        let center = width / 2.0;
        if let Some(manifest) = &self.shell.manifest {
            let restored = self.shell.history.restoredLabel.as_ref().filter(|_| !preview && self.shell.notice.is_none());
            let y = if (self.shell.notice.is_some() || restored.is_some()) && self.shell.dialog.is_none() { 6.0 } else { h / 2.0 - 10.0 };
            self.bounded_text(left + 36.0, y, &manifest.name, 15.0, TEXT, Some(center - 280.0));
            self.suffix(format!("{} 张", manifest.photos.len()), 12.0);
            if let Some(label) = restored.filter(|_| self.shell.dialog.is_none()) {
                self.bounded_text(left + 36.0, 30.0, label, 12.0, KEEP, Some(center - 190.0));
            }
        }
        self.round(center - 118.0, h / 2.0 - 18.0, 236.0, 36.0, 10.0, Srgb::rgb(0xEFF1F5));
        for (x, title, symbol, active, id) in [
            (center - 115.0, copy::PREVIEW_TITLE, IconKind::Eye, preview, ControlId::SwitchPreview),
            (center, copy::PICK_TITLE, IconKind::List, !preview, ControlId::SwitchPick),
        ] {
            let color = if active { ACCENT } else { SECONDARY };
            self.card(x, h / 2.0 - 15.0, 115.0, 30.0, id, ButtonStyle::Segment(active));
            self.icon(symbol, x + 17.0, h / 2.0 - 10.0, 20.0, color);
            self.text(x + 45.0, h / 2.0 - 9.0, title, 13.0, color);
        }
        if self.shell.canReanalyze() {
            self.card(center + 134.0, h / 2.0 - 15.0, 78.0, 30.0, ControlId::Reanalyze, ButtonStyle::Quiet);
            self.center_text(center + 134.0, h / 2.0 - 7.0, 78.0, copy::REANALYZE, 13.0, SECONDARY);
        }
        self.help(h, left);
    }
}
