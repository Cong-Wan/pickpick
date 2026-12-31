// version: 1.0
// author: wilbur
// decription: 日期侧栏、每日统计和照片分组卡片

use super::*;
use pickpick_core::{DayGrouping, GroupingSnapshot, SnapshotGroup};
use std::collections::HashMap;

fn heading(key: &str) -> Option<(String, String)> {
    let mut parts = key.split('-').map(|value| value.parse::<usize>().ok());
    let (year, month, day) = (parts.next()??, parts.next()??, parts.next()??);
    if !(1..=9999).contains(&year) || !(1..=12).contains(&month) || !(1..=31).contains(&day) { return None; }
    let offsets = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4];
    let y = year - usize::from(month < 3);
    let index = (y + y / 4 - y / 100 + y / 400 + offsets[month - 1] + day) % 7;
    let weekday = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][index];
    Some((format!("{month} 月 {day} 日"), weekday.into()))
}

fn complete(day: &DayGrouping, source: GroupingSource) -> bool {
    if day.day_key.is_empty() { return false; }
    if source == GroupingSource::Sample { return true; }
    source == GroupingSource::Similarity && day.failures.is_empty()
        && day.photo_summaries.as_ref().is_some_and(|items| items.len() == day.ordered_ids.len() && items.iter().all(|item| item.analyzed))
        && day.pair_summary.as_ref().is_some_and(|pairs| pairs.source_unavailable_count == 0 && pairs.compute_failed_count == 0)
}

fn times(group: &SnapshotGroup, clocks: &HashMap<&str, (i32, i32, i32)>) -> String {
    let mut times = group.member_ids.iter().filter_map(|id| clocks.get(id.as_str()));
    let Some(first) = times.next() else { return String::new(); };
    let (start, end) = times.fold((first, first), |(min, max), entry| (min.min(entry), max.max(entry)));
    let clock = |&(h, m, s): &(i32, i32, i32)| format!("{h:02}:{m:02}:{s:02}");
    if start == end { clock(start) } else { format!("{} – {}", clock(start), clock(end)) }
}

impl Pen<'_> {
    pub(super) fn groups(&mut self) {
        self.chrome(false);
        let Some(snapshot) = &self.shell.snapshot else { return; };
        let view = GroupViewport::new(self.metrics);
        let sidebar = library_sidebar_width(self.metrics.narrow());
        let width = library_content_width(self.metrics.width);
        let x = (self.metrics.width + sidebar - width) / 2.0;
        self.sidebar(snapshot, view, sidebar);
        let Some(day) = snapshot.days.iter().find(|day| Some(&day.day_key) == self.shell.selected_day.as_ref()) else {
            self.center_text(x, self.metrics.height / 2.0 - 24.0, width, "图库中已没有照片", 22.0, TEXT);
            self.center_text(x, self.metrics.height / 2.0 + 16.0, width, "可从文件操作结果或首页的原件恢复放回照片。", 14.0, SECONDARY);
            return;
        };
        self.summary(day, x, width);
        let normal = day.normal_group.is_some();
        let groups = day.groups();
        let total = view.rows(groups.len(), normal);
        let last = view.last_offset(total, normal);
        let offset = self.shell.group_offset.min(last);
        if last > 0 {
            let track = self.metrics.height - view.card_top - 8.0;
            let thumb = (track * view.visible_rows(offset, total, normal) as f64 / total as f64).max(28.0);
            let top = view.card_top + (track - thumb) * offset as f64 / last as f64;
            self.round(self.metrics.width - 8.0, top, 4.0, thumb, 2.0, Srgb::rgb(0xCDD2DA));
        }
        let conclusive = complete(day, snapshot.source);
        if !normal && offset == 0 {
            self.section(x, view.card_top, GroupKind::Normal, 0);
            let empty = if conclusive { "当天的照片均已归入相似组" } else { "比较不完整，可逐张挑选" };
            self.empty(x, view.card_top + view.heading, width, empty);
        }
        let narrow = self.metrics.narrow();
        let card = similar_card_width(width, day.similar_groups.len(), narrow);
        let clocks: HashMap<_, _> = self.shell.manifest.iter().flat_map(|album| &album.photos)
            .filter(|photo| photo.captured.year > 0).map(|photo| {
                let time = photo.captured;
                (photo.id.as_str(), (time.hour, time.minute, time.second))
            }).collect();
        for (index, group) in groups.iter().enumerate() {
            let row = view.row_for(index, normal);
            if row < offset { continue; }
            let y = view.row_y(row, offset, normal) + view.prefix(row, normal);
            if y - view.heading >= self.metrics.height { break; }
            let similar = group.kind == GroupKind::Similar;
            let number = if similar { index + 1 - usize::from(normal) } else { 0 };
            if number <= 1 {
                let count = if similar { day.similar_groups.len() } else { group.member_ids.len() };
                self.section(x, y - view.heading, group.kind, count);
            }
            if y >= self.metrics.height { break; }
            let (left, w) = if similar { (x + ((number - 1) % view.columns) as f64 * (card + similar_grid_gap(narrow)), card) } else { (x, width) };
            self.tile(group, number, left, y, w, view.row_height(row, normal), self.shell.group_focus == Some(index), times(group, &clocks));
        }
        if day.similar_groups.is_empty() {
            let y = view.card_top + if normal { view.row_span(0, true) } else { view.heading + 60.0 + view.spacing };
            self.section(x, y, GroupKind::Similar, 0);
            let empty = match snapshot.source {
                _ if day.day_key.is_empty() => copy::UNKNOWN_DAY_PICK,
                GroupingSource::DateOnly => copy::NOT_ANALYZED,
                _ if conclusive => "当天没有相似照片",
                _ if day.photo_summaries.as_ref().is_some_and(|items| !items.is_empty() && items.len() == day.ordered_ids.len() && items.iter().all(|item| !item.analyzed)) => "当天全部照片均未能分析，仅逐张挑选",
                _ => "比较不完整，可逐张挑选",
            };
            self.empty(x, y + view.heading, width, empty);
        }
    }

    fn sidebar(&mut self, snapshot: &GroupingSnapshot, view: GroupViewport, width: f64) {
        let header = self.metrics.header_height();
        let narrow = self.metrics.narrow();
        let short = self.metrics.short();
        let pad = if narrow { 18.0 } else { 24.0 };
        let top = header + if short { 14.0 } else { 26.0 };
        self.fill(0.0, header, width, self.metrics.height - header, SURFACE);
        self.fill(width - 1.0, header, 1.0, self.metrics.height - header, DIVIDER);
        self.icon(IconKind::Calendar, pad, top, 18.0, SECONDARY);
        self.text(pad + 31.0, top, copy::DATES, 13.0, SECONDARY);
        self.bold();
        self.center_text(width - pad - 40.0, top + 1.0, 48.0, format!("{} 天", snapshot.days.len()), 12.0, SECONDARY);
        let last = snapshot.days.len().saturating_sub(view.date_rows);
        let offset = self.shell.date_offset.min(last);
        if last > 0 {
            let track = view.date_rows as f64 * view.date_row_height - 6.0;
            let thumb = (track * view.date_rows as f64 / snapshot.days.len() as f64).max(28.0);
            let top = view.dates + (track - thumb) * offset as f64 / last as f64;
            self.round(width - 7.0, top, 3.0, thumb, 1.5, Srgb::rgb(0xCDD2DA));
        }
        let cover = pickpick_rules::library_cover_side(narrow);
        let margin = pad - 9.0;
        let mut y = view.dates;
        for day in snapshot.days.iter().skip(offset).take(view.date_rows) {
            let selected = self.shell.selected_day.as_ref() == Some(&day.day_key);
            let counts = self.shell.reviews.counts(&day.ordered_ids);
            let h = view.date_row_height - 6.0;
            self.card(margin, y, width - 2.0 * margin, h, ControlId::SelectDay(day.day_key.clone()), ButtonStyle::Day(selected));
            let left = margin + (h - cover) / 2.0;
            if let Some(id) = day.ordered_ids.first() { self.thumbnail(id, left, y + (h - cover) / 2.0, cover, cover, false); }
            let x = left + cover + if narrow { 8.0 } else { 12.0 };
            let date = if day.day_key.is_empty() { copy::UNKNOWN_DAY.into() } else { day.day_key.replace('-', ".") };
            self.bounded_text(x, y + h / 2.0 - 18.0, date, if narrow { 13.0 } else { 14.0 }, if selected { ACCENT } else { TEXT }, Some(width - margin - x - 20.0));
            let state = if counts.pending() == 0 { " · 已完成" } else { "" };
            self.bounded_text(x, y + h / 2.0 + 2.0, format!("{} 张{state}", counts.total), 12.0, SECONDARY, Some(width - margin - x - 10.0));
            if selected { self.icon(IconKind::Next, width - margin - 23.0, y + h / 2.0 - 7.0, 14.0, ACCENT); }
            y += view.date_row_height;
        }
        if let Some(day) = snapshot.days.iter().find(|day| Some(&day.day_key) == self.shell.selected_day.as_ref()) {
            let note = if snapshot.source == GroupingSource::Similarity && !day.day_key.is_empty() && !complete(day, snapshot.source) {
                "部分照片未完成比较"
            } else { grouping_note(snapshot.source == GroupingSource::Sample, snapshot.source == GroupingSource::DateOnly, &day.day_key) };
            let detail = if snapshot.selection_provenance.is_some() { format!("上次分析 · {note}") } else { note.into() };
            let top = view.details - if day.time_fallback_count > 0 { 16.0 } else { 0.0 };
            self.text(pad, top, "当日分析", 13.0, TEXT);
            self.bold();
            self.icon(IconKind::Info, pad, top + 23.0, 14.0, SECONDARY);
            self.bounded_text(pad + 20.0, top + 22.0, detail, 12.0, SECONDARY, Some(width - 2.0 * pad - 17.0));
            if day.time_fallback_count > 0 {
                self.bounded_text(pad, top + 39.0, format!("{} 张使用文件修改时间", day.time_fallback_count), 12.0, SECONDARY, Some(width - 2.0 * pad));
            }
        }
        let counts = self.shell.reviews.counts(&self.shell.preview_order());
        let progress = view.details + if short { 49.0 } else { 57.0 };
        self.text(pad, progress, "图库进度", 13.0, TEXT);
        self.bold();
        self.text(pad, progress + 22.0, format!("已处理 {} / {} 张", counts.processed(), counts.total), 12.0, SECONDARY);
        self.progress_bar(pad, progress + 48.0, width - 2.0 * pad, counts.processed() as f64 / counts.total.max(1) as f64);
        let files = progress + if short { 62.0 } else { 72.0 };
        self.text(pad, files, "文件操作说明", 13.0, TEXT);
        self.bold();
        self.text(pad, files + 22.0, if self.shell.is_sample() { "示例照片仅供挑选" } else { "确认后回收副本并保护原件" }, 12.0, SECONDARY);
        self.text(pad, self.metrics.height - if short { 28.0 } else { 40.0 }, copy::version(), 12.0, SECONDARY);
    }

    fn summary(&mut self, day: &DayGrouping, x: f64, width: f64) {
        let counts = self.shell.reviews.counts(&day.ordered_ids);
        let y = self.metrics.header_height() + if self.metrics.short() { 18.0 } else { 30.0 };
        let (title, weekday) = heading(&day.day_key).unwrap_or_else(|| (copy::UNKNOWN_DAY.into(), String::new()));
        self.text(x, y, title, 25.0, TEXT);
        self.bold();
        self.suffix(weekday, 15.0);
        self.text(x, y + 35.0, format!("共 {} 张照片 · {} 个分组", counts.total, day.groups().len()), 13.0, SECONDARY);
        let residual = day.ordered_ids.iter().filter(|id| self.shell.is_residual(id)).count();
        let enabled = !self.shell.is_sample() && (counts.deleted > 0 || residual > 0);
        let trash = if self.shell.is_sample() { format!("待删除 {} · 示例", counts.deleted) }
            else if residual > 0 { format!("待删除 {} · 残留 {residual}", counts.deleted) } else { format!("待删除 {}", counts.deleted) };
        let extra = if self.shell.is_sample() || residual > 0 { 76.0 } else { 0.0 };
        let end = x + width;
        let left = end - 90.0 - extra;
        let stride = if counts.kept > 99 || counts.liked > 99 { 104.0 } else { 86.0 };
        let text = Srgb::rgb(0x495463);
        for (offset, kind, color, label) in [
            (2.0, IconKind::Check, KEEP, format!("保留 {}", counts.kept)),
            (1.0, IconKind::Heart, LIKE, format!("喜欢 {}", counts.liked)),
        ] {
            self.icon(kind, left - stride * offset, y + 19.0, 16.0, color);
            self.text(left - stride * offset + 23.0, y + 18.0, label, 13.0, text);
        }
        if enabled { self.card(left - 5.0, y + 10.0, end - left + 5.0, 32.0, ControlId::TrashOpen, ButtonStyle::Quiet); }
        self.icon(IconKind::Bin, left + 2.0, y + 18.0, 18.0, if enabled { DELETE_TEXT } else { Srgb::rgb(0xE9C7C7) });
        self.bounded_text(left + 28.0, y + 18.0, trash, 13.0, if enabled { text } else { Srgb::rgb(0xA7AFBC) }, Some(end - left - 24.0));
        let failed = day.failures.len();
        if failed > 0 {
            let details = day.failures.iter().enumerate().map(|(index, failure)| {
                format!("{}. {} · {}", index + 1, self.shell.display_name(&failure.photo_id), failure.reason)
            }).collect::<Vec<_>>().join("\n");
            self.card(end - 165.0, y + 48.0, 165.0, 28.0, ControlId::TrashShowFull(details), ButtonStyle::Quiet);
            self.center_text(end - 165.0, y + 54.0, 165.0, format!("{failed} 张分析失败 · 查看详情"), 12.0, DELETE_TEXT);
        }
    }

    fn section(&mut self, x: f64, y: f64, kind: GroupKind, count: usize) {
        let (glyph, unit) = if kind == GroupKind::Similar { (IconKind::Stack, "组") } else { (IconKind::Photo, "张") };
        self.icon(glyph, x + 1.0, y + 1.0, 20.0, SECONDARY);
        self.text(x + 32.0, y, pages::group_kind_label(kind), 16.0, TEXT);
        self.bold();
        self.suffix(format!("{count} {unit}"), 12.0);
    }

    fn empty(&mut self, x: f64, y: f64, width: f64, label: &str) {
        self.round(x, y, width, 60.0, 10.0, DIVIDER);
        self.round(x + 1.0, y + 1.0, width - 2.0, 58.0, 9.0, BACKGROUND);
        self.center_text(x, y + 21.0, width, label, 14.0, SECONDARY);
    }

    fn tile(&mut self, group: &SnapshotGroup, number: usize, x: f64, y: f64, w: f64, h: f64, focus: bool, time: String) {
        let similar = group.kind == GroupKind::Similar;
        let image = if similar { similar_collage_height(self.metrics.height) } else { normal_card_height(self.metrics.height) };
        self.card(x, y, w, h, ControlId::OpenGroup(group.group_id.clone()), ButtonStyle::Tile(focus));
        if similar {
            let template = self.shell.reviews.group_review(&group.group_id).template_photo_id;
            let cover = template.as_ref().filter(|id| group.member_ids.contains(id));
            let ids: Vec<_> = cover.into_iter().chain(group.member_ids.iter().filter(|id| Some(*id) != cover)).take(3).collect();
            if ids.len() == 3 {
                let right = similar_three_right_column_width(w);
                self.thumbnail(ids[0], x, y, w - right - 2.0, image, false);
                self.thumbnail(ids[1], x + w - right, y, right, (image - 2.0) / 2.0, false);
                self.thumbnail(ids[2], x + w - right, y + (image + 2.0) / 2.0, right, (image - 2.0) / 2.0, false);
            } else {
                let cell = (w + 2.0) / ids.len().max(1) as f64;
                for (i, id) in ids.iter().enumerate() { self.thumbnail(id, x + i as f64 * cell, y, cell - 2.0, image, false); }
            }
        } else {
            let columns = normal_card_columns(w, group.member_ids.len());
            let sampled = normal_card_sample_ids(&group.member_ids, columns);
            let mut left = x;
            for (id, width) in sampled.iter().zip(normal_card_cell_widths(w, columns, 1.0)) {
                self.thumbnail_with_fill(id, left, y, width, image, false, true);
                left += width + 2.0;
            }
        }
        let counts = self.shell.reviews.counts(&group.member_ids);
        let badge = 51.0 + 7.0 * counts.total.to_string().len() as f64;
        self.list.decals.push(RectCmd { x: x + 12.0, y: y + 12.0, width: badge, height: 22.0, radius: 6.0, color: Srgb::rgb(0x0C0C0F).with_alpha(181) });
        self.icon(if similar { IconKind::Stack } else { IconKind::Photo }, x + 21.0, y + 16.0, 15.0, SURFACE);
        self.text(x + 41.0, y + 15.0, format!("{} 张", counts.total), 12.0, SURFACE);
        let done = counts.pending() == 0;
        let state = if done { "已完成" } else if counts.processed() > 0 { "继续挑选" } else if similar { "开始对比" } else { "开始挑选" };
        let color = if done { KEEP } else { ACCENT };
        let pad = if self.metrics.narrow() { 14.0 } else if similar { 17.0 } else { 24.0 };
        let mid = y + (h + image) / 2.0;
        let label = if similar { format!("相似组 {number:02}") } else { copy::NORMAL_PHOTOS.into() };
        let residual = group.member_ids.iter().filter(|id| self.shell.is_residual(id)).count();
        let detail = if residual > 0 { format!("{residual} 张残留须复核") } else { time };
        self.text(x + pad, mid - if similar && !detail.is_empty() { 20.0 } else { 10.0 }, label, 15.0, TEXT);
        self.bold();
        let (tx, ty, tw) = if similar { (x + pad, mid + 3.0, w - pad * 2.0 - 78.0) } else { (x + pad + 70.0, mid - 8.0, w - 200.0) };
        self.bounded_text(tx, ty, detail, if self.metrics.narrow() { 11.0 } else { 12.0 }, if residual > 0 { DELETE_TEXT } else { SECONDARY }, Some(tw));
        self.text(x + w - pad - if done { 60.0 } else { 72.0 }, mid - 8.0, state, 13.0, color);
        self.icon(if done { IconKind::Check } else { IconKind::Next }, x + w - pad - 14.0, mid - 7.0, 15.0, color);
        if counts.processed() > 0 {
            let width = w - 18.0;
            for (width, color) in [(width, DIVIDER), (width * counts.processed() as f64 / counts.total as f64, ACCENT)] {
                self.list.decals.push(RectCmd { x: x + 9.0, y: y + h - 3.0, width, height: 3.0, radius: 1.5, color });
            }
        }
    }
}
