// version: 1.0
// author: wilbur
// decription: 分组请求与分组快照的发布前校验

//! 对齐 `groupingValidator.swift`。只返回 `Result`。
//! 失败时调用方的旧快照不会被替换；`publish_if_valid` 在错误返回前不写入。

use std::collections::{BTreeMap, BTreeSet};

use crate::ids::stable_group_id;
use crate::models::{
    AcceptedLibrary, DayGrouping, GroupingRequest, GroupingSnapshot, GroupingSource, PhotoAsset,
    SnapshotGroup, SourceKind,
};
use crate::partition::{partition_batches, preset_days};
use crate::review::GroupKind;

pub fn validate_request(
    request: &GroupingRequest,
    library: &AcceptedLibrary,
    expected_source: GroupingSource,
) -> Result<(), String> {
    let manifest = &library.manifest;
    if request.library_id != manifest.library_id {
        return Err(format!("请求图库 ID 与已接受清单不一致：{}", request.library_id));
    }
    if request.manifest_revision != library.revision {
        return Err("请求清单版本与已接受版本不一致".to_string());
    }
    if request.root != manifest.root {
        return Err("请求根目录身份与已接受清单不一致".to_string());
    }
    let original = &manifest.photos;
    if original.is_empty() {
        return Err("已接受清单没有照片".to_string());
    }
    if request.photos.len() != original.len() {
        return Err(format!(
            "请求照片数与原清单不一致：请求 {} 张，原清单 {} 张",
            request.photos.len(),
            original.len()
        ));
    }
    let mut seen = BTreeSet::new();
    for index in 0..original.len() {
        let expected = &original[index];
        let photo = &request.photos[index];
        if photo.id.is_empty() {
            return Err(format!("第 {} 张照片 ID 为空", index + 1));
        }
        if !seen.insert(photo.id.as_str()) {
            return Err(format!("请求照片 ID 重复：{}", photo.id));
        }
        if photo.id != expected.id {
            return Err(format!(
                "第 {} 张照片与原清单预览顺序不一致：请求 {}，原清单 {}",
                index + 1,
                photo.id,
                expected.id
            ));
        }
        if photo.library_id != manifest.library_id {
            return Err(format!("照片所属图库与清单不一致：{}", photo.display_name));
        }
        if photo.display_name != expected.display_name {
            return Err(format!("照片显示名与原清单不一致：{}", photo.display_name));
        }
        if photo.sample != expected.sample {
            return Err(format!("照片场景帧与原清单不一致：{}", photo.display_name));
        }
        if photo.files.len() != expected.files.len() {
            return Err(format!(
                "照片源文件数量与原清单不一致：{} 请求 {} 个，原清单 {} 个",
                photo.display_name,
                photo.files.len(),
                expected.files.len()
            ));
        }
        for file_index in 0..photo.files.len() {
            let file = &photo.files[file_index];
            let expected_file = &expected.files[file_index];
            if file.path != expected_file.path
                || file.relative_name != expected_file.relative_name
                || file.kind != expected_file.kind
                || file.version != expected_file.version
                || file.content_version != expected_file.content_version
            {
                return Err(format!(
                    "照片源文件与原清单不一致：{} {}",
                    photo.display_name, file.relative_name
                ));
            }
            if file.pixel_width < 0 || file.pixel_height < 0 || !(0..=8).contains(&file.exif_orientation) {
                return Err(format!(
                    "照片源文件尺寸或方向无效：{} {}",
                    photo.display_name, file.relative_name
                ));
            }
        }
        if manifest.is_sample() && photo.captured != expected.captured {
            return Err(format!("示例照片虚拟时间与原清单不一致：{}", photo.display_name));
        }
        if expected_source == GroupingSource::Sample && photo.sample.is_none() {
            return Err(format!("示例来源的请求照片缺少场景帧：{}", photo.display_name));
        }
        if expected_source == GroupingSource::Similarity && photo.files.is_empty() {
            return Err(format!("相似度来源的请求照片没有源文件：{}", photo.display_name));
        }
    }
    Ok(())
}

pub fn validate_snapshot(
    snapshot: &GroupingSnapshot,
    request: &GroupingRequest,
    library: &AcceptedLibrary,
    expected_source: GroupingSource,
) -> Result<(), String> {
    validate_request(request, library, expected_source)?;
    if snapshot.request_id != request.request_id {
        return Err("快照请求 ID 与当前请求不一致".to_string());
    }
    if snapshot.library_id != request.library_id {
        return Err("快照图库 ID 与请求不一致".to_string());
    }
    if snapshot.manifest_revision != request.manifest_revision {
        return Err("快照清单版本与请求不一致".to_string());
    }
    if snapshot.source != expected_source {
        return Err(format!(
            "快照来源与绑定来源不一致：快照 {}，绑定 {}",
            snapshot.source.name(),
            expected_source.name()
        ));
    }
    let batches = partition_batches(&request.photos)?;
    let mut seen_day_keys = BTreeSet::new();
    for day in &snapshot.days {
        let label = day_label(&day.day_key);
        if day.ordered_ids.is_empty() {
            return Err(format!("快照存在空日期：{label}"));
        }
        if !seen_day_keys.insert(day.day_key.as_str()) {
            return Err(format!("快照日期重复：{label}"));
        }
    }
    if snapshot.days.len() != batches.len() {
        return Err(format!(
            "快照日期数与请求不一致：快照 {} 天，请求 {} 天",
            snapshot.days.len(),
            batches.len()
        ));
    }
    let mut photos_by_id = BTreeMap::new();
    for photo in &request.photos {
        photos_by_id.insert(photo.id.as_str(), photo);
    }
    let presets = if snapshot.source == GroupingSource::Sample {
        preset_days(&request.photos)?
    } else {
        Vec::new()
    };
    let mut group_ids = BTreeSet::new();
    for index in 0..batches.len() {
        let batch = &batches[index];
        let day = &snapshot.days[index];
        let label = day_label(&day.day_key);
        let batch_label = day_label(&batch.day_key);
        if day.day_key != batch.day_key {
            return Err(format!(
                "快照第 {} 个日期与请求不一致：快照 {label}，请求 {batch_label}",
                index + 1
            ));
        }
        let batch_ids: Vec<&str> = batch.photos.iter().map(|photo| photo.id.as_str()).collect();
        let day_ids: Vec<&str> = day.ordered_ids.iter().map(String::as_str).collect();
        if day_ids != batch_ids {
            return Err(format!("日期 {label} 的有序照片与请求不一致"));
        }
        if day.time_fallback_count != batch.time_fallback_count {
            return Err(format!(
                "日期 {label} 的时间回退数与请求不一致：快照 {}，请求 {}",
                day.time_fallback_count, batch.time_fallback_count
            ));
        }
        let mut positions = BTreeMap::new();
        for (position, id) in day.ordered_ids.iter().enumerate() {
            positions.insert(id.as_str(), position);
        }
        let mut coverage: BTreeMap<&str, i32> = BTreeMap::new();
        let known_day = !day.day_key.is_empty();
        let needs_core = snapshot.source == GroupingSource::Similarity && known_day;
        if let Some(normal) = &day.normal_group {
            check_group(
                normal,
                GroupKind::Normal,
                &day.day_key,
                &snapshot.library_id,
                snapshot.source,
                &positions,
                &mut coverage,
                &mut group_ids,
                false,
            )?;
        }
        let mut first_positions = Vec::new();
        for group in &day.similar_groups {
            check_group(
                group,
                GroupKind::Similar,
                &day.day_key,
                &snapshot.library_id,
                snapshot.source,
                &positions,
                &mut coverage,
                &mut group_ids,
                needs_core,
            )?;
            let first_id = group.member_ids.first().map(String::as_str).unwrap_or("");
            let Some(first) = positions.get(first_id).copied() else {
                return Err(format!("日期 {label} 的相似组成员不属于当日"));
            };
            first_positions.push(first);
        }
        if first_positions.len() >= 2 {
            for position in 1..first_positions.len() {
                if first_positions[position] <= first_positions[position - 1] {
                    return Err(format!("日期 {label} 的相似组未按首张位置递增"));
                }
            }
        }
        if !known_day {
            if !day.similar_groups.is_empty() {
                return Err("日期未知的分组出现相似组".to_string());
            }
            match &day.normal_group {
                Some(normal) if normal.member_ids == day.ordered_ids => {}
                _ => return Err("日期未知的正常组未覆盖全部照片".to_string()),
            }
            require_no_analysis(day, &label)?;
        } else {
            match snapshot.source {
                GroupingSource::DateOnly => {
                    if !day.similar_groups.is_empty() {
                        return Err(format!("按日分组的日期 {label} 出现相似组"));
                    }
                    match &day.normal_group {
                        Some(normal) if normal.member_ids == day.ordered_ids => {}
                        _ => return Err(format!("按日分组的日期 {label} 正常组未覆盖全日")),
                    }
                    require_no_analysis(day, &label)?;
                }
                GroupingSource::Sample => {
                    let preset = &presets[index];
                    if day.similar_groups.len() != preset.similar_members.len() {
                        return Err(format!(
                            "示例日期 {label} 的相似组数量与预置场景不一致：快照 {}，预置 {}",
                            day.similar_groups.len(),
                            preset.similar_members.len()
                        ));
                    }
                    for (group_index, members) in preset.similar_members.iter().enumerate() {
                        if &day.similar_groups[group_index].member_ids != members {
                            return Err(format!(
                                "示例日期 {label} 第 {} 个相似组成员或顺序与预置场景不一致",
                                group_index + 1
                            ));
                        }
                    }
                    if preset.normal_ids.is_empty() {
                        if day.normal_group.is_some() {
                            return Err(format!("示例日期 {label} 出现预置场景之外的正常组"));
                        }
                    } else {
                        match &day.normal_group {
                            Some(normal) if normal.member_ids == preset.normal_ids => {}
                            _ => return Err(format!("示例日期 {label} 的正常组成员或顺序与预置场景不一致")),
                        }
                    }
                    require_no_analysis(day, &label)?;
                }
                GroupingSource::Similarity => check_core(day, &label, &positions, &photos_by_id)?,
            }
        }
        for id in &day.ordered_ids {
            if coverage.get(id.as_str()).copied() != Some(1) {
                return Err(format!("日期 {label} 的照片未恰好归属一个分组：{id}"));
            }
        }
        if coverage.len() != day.ordered_ids.len() {
            return Err(format!("日期 {label} 的分组包含当日之外的照片"));
        }
    }
    let analyzed = snapshot.source == GroupingSource::Similarity && batches.iter().any(|batch| !batch.day_key.is_empty());
    let fingerprints = [
        &snapshot.algorithm_version,
        &snapshot.feature_fingerprint,
        &snapshot.evidence_fingerprint,
        &snapshot.config_fingerprint,
    ];
    if analyzed {
        for value in fingerprints {
            if value.as_ref().map(|text| text.is_empty()).unwrap_or(true) {
                return Err("执行核心分析的快照缺少算法版本或指纹".to_string());
            }
        }
    } else {
        for value in fingerprints {
            if value.is_some() {
                return Err("未执行核心分析的快照带有算法版本或指纹".to_string());
            }
        }
    }
    Ok(())
}

/// 校验通过才替换。失败时 `current` 保持调用前的值。
pub fn publish_if_valid(
    current: &mut GroupingSnapshot,
    incoming: GroupingSnapshot,
    request: &GroupingRequest,
    library: &AcceptedLibrary,
    expected_source: GroupingSource,
) -> Result<(), String> {
    validate_snapshot(&incoming, request, library, expected_source)?;
    *current = incoming;
    Ok(())
}

fn check_group<'a>(
    group: &'a SnapshotGroup,
    kind: GroupKind,
    day_key: &str,
    library_id: &str,
    source: GroupingSource,
    positions: &BTreeMap<&str, usize>,
    coverage: &mut BTreeMap<&'a str, i32>,
    group_ids: &mut BTreeSet<String>,
    min_pair_required: bool,
) -> Result<(), String> {
    let label = day_label(day_key);
    if group.group_id.is_empty() {
        return Err(format!("日期 {label} 存在空组 ID"));
    }
    if !group_ids.insert(group.group_id.clone()) {
        return Err(format!("组 ID 重复：{}", group.group_id));
    }
    if group.kind != kind {
        return Err(format!("组 {} 的类型与所在位置不一致", group.group_id));
    }
    let minimum = if kind == GroupKind::Normal { 1 } else { 2 };
    if group.member_ids.len() < minimum {
        return Err(format!("组 {} 的成员数不足", group.group_id));
    }
    let mut last = -1isize;
    for id in &group.member_ids {
        if id.is_empty() {
            return Err(format!("组 {} 存在空成员 ID", group.group_id));
        }
        let Some(position) = positions.get(id.as_str()).copied() else {
            return Err(format!("组 {} 的成员不属于日期 {label}：{id}", group.group_id));
        };
        if position as isize <= last {
            return Err(format!("组 {} 的成员未按日内顺序严格递增", group.group_id));
        }
        last = position as isize;
        *coverage.entry(id.as_str()).or_insert(0) += 1;
    }
    if min_pair_required {
        match group.min_pair_score {
            Some(score) if is_unit(score) => {}
            _ => return Err(format!("核心相似组 {} 缺少有效的最低分", group.group_id)),
        }
        match (&group.min_pair_first, &group.min_pair_second) {
            (Some(first), Some(second))
                if first != second && group.member_ids.iter().any(|id| id == first) && group.member_ids.iter().any(|id| id == second) => {}
            _ => return Err(format!("核心相似组 {} 的最低分照片对不在组内", group.group_id)),
        }
    } else if group.min_pair_score.is_some() || group.min_pair_first.is_some() || group.min_pair_second.is_some() {
        return Err(format!("组 {} 不应带有最低分信息", group.group_id));
    }
    let expected_id = match kind {
        GroupKind::Normal => Some(stable_group_id(kind, library_id, day_key, &group.member_ids)),
        GroupKind::Similar if source == GroupingSource::Sample => {
            Some(stable_group_id(kind, library_id, day_key, &group.member_ids))
        }
        GroupKind::Similar => None,
    };
    if let Some(expected_id) = expected_id {
        if group.group_id != expected_id {
            return Err(format!(
                "组 {} 的 ID 与稳定组 ID 不一致：应为 {expected_id}",
                group.group_id
            ));
        }
    }
    Ok(())
}

fn require_no_analysis(day: &DayGrouping, label: &str) -> Result<(), String> {
    if day.photo_summaries.is_some() {
        return Err(format!("日期 {label} 不应带有首次提取摘要"));
    }
    if day.pair_summary.is_some() {
        return Err(format!("日期 {label} 不应带有照片对汇总"));
    }
    if !day.failures.is_empty() {
        return Err(format!("日期 {label} 不应带有核心失败列表"));
    }
    Ok(())
}

fn check_core(
    day: &DayGrouping,
    label: &str,
    positions: &BTreeMap<&str, usize>,
    photos_by_id: &BTreeMap<&str, &PhotoAsset>,
) -> Result<(), String> {
    let Some(summaries) = &day.photo_summaries else {
        return Err(format!("日期 {label} 缺少首次提取摘要"));
    };
    if summaries.len() != day.ordered_ids.len() {
        return Err(format!(
            "日期 {label} 的摘要数量与照片数不一致：摘要 {}，照片 {}",
            summaries.len(),
            day.ordered_ids.len()
        ));
    }
    let Some(pairs) = &day.pair_summary else {
        return Err(format!("日期 {label} 缺少照片对汇总"));
    };
    let mut failed_ids = BTreeSet::new();
    for (position, summary) in summaries.iter().enumerate() {
        if summary.photo_id != day.ordered_ids[position] {
            return Err(format!("日期 {label} 的摘要顺序与日内顺序不一致：{}", summary.photo_id));
        }
        if summary.analyzed {
            let Some(used) = summary.used_source else {
                return Err(format!("已分析照片缺少实际来源：{}", summary.photo_id));
            };
            let files = photos_by_id.get(summary.photo_id.as_str()).map(|photo| photo.files.as_slice()).unwrap_or(&[]);
            match used {
                SourceKind::Jpeg => {
                    if !files.iter().any(|file| file.kind != crate::models::FileKind::Raw) {
                        return Err(format!("照片 {} 没有可用于普通图像的源", summary.photo_id));
                    }
                }
                SourceKind::RawPreview | SourceKind::RawDecode => {
                    if !files.iter().any(|file| file.kind == crate::models::FileKind::Raw) {
                        return Err(format!("照片 {} 没有 RAW 源", summary.photo_id));
                    }
                }
            }
            if summary.source_width <= 0 || summary.source_height <= 0 {
                return Err(format!("已分析照片缺少有效源尺寸：{}", summary.photo_id));
            }
        } else {
            if summary.used_source.is_some() {
                return Err(format!("失败项带有实际来源：{}", summary.photo_id));
            }
            if summary.source_width < 0 || summary.source_height < 0 {
                return Err(format!("失败项的源尺寸无效：{}", summary.photo_id));
            }
            failed_ids.insert(summary.photo_id.as_str());
        }
        if summary.keypoints < 0 || summary.weak_keypoints < 0 {
            return Err(format!("摘要关键点数为负：{}", summary.photo_id));
        }
        let quality = &summary.quality;
        if !is_unit(quality.exposure_good)
            || !is_unit(quality.median_luma)
            || !is_unit(quality.sharpness)
            || !(0..=64).contains(&quality.active_cells)
        {
            return Err(format!("摘要质量值越界：{}", summary.photo_id));
        }
    }
    let mut failure_ids = BTreeSet::new();
    for item in &day.failures {
        if !positions.contains_key(item.photo_id.as_str()) {
            return Err(format!("日期 {label} 的失败照片不属于当日：{}", item.photo_id));
        }
        if item.reason.is_empty() {
            return Err(format!("日期 {label} 的失败记录缺少原因：{}", item.photo_id));
        }
        if !failure_ids.insert(item.photo_id.as_str()) {
            return Err(format!("日期 {label} 的失败照片重复记录：{}", item.photo_id));
        }
        if !failed_ids.contains(item.photo_id.as_str()) {
            return Err(format!("日期 {label} 首次提取成功的照片出现重取失败：{}", item.photo_id));
        }
    }
    if failure_ids != failed_ids {
        return Err(format!("日期 {label} 的失败项缺少失败记录"));
    }
    if !failed_ids.is_empty() {
        let Some(normal) = &day.normal_group else {
            return Err(format!("日期 {label} 首次提取失败的照片未进入正常组"));
        };
        for id in &failed_ids {
            if !normal.member_ids.iter().any(|member| member == id) {
                return Err(format!("日期 {label} 首次提取失败的照片未进入正常组：{id}"));
            }
        }
    }
    let photo_count = day.ordered_ids.len() as u64;
    let total_pairs = if photo_count >= 2 { photo_count * (photo_count - 1) / 2 } else { 0 };
    let analyzed_count = photo_count - failed_ids.len() as u64;
    let comparable_pairs = if analyzed_count >= 2 { analyzed_count * (analyzed_count - 1) / 2 } else { 0 };
    if pairs.total_pairs != total_pairs {
        return Err(format!(
            "日期 {label} 的照片对总数与照片数不符：汇总 {}，应为 {total_pairs}",
            pairs.total_pairs
        ));
    }
    match (pairs.compared_pairs, pairs.skipped_pairs) {
        (Some(compared), Some(skipped)) if compared + skipped == total_pairs => {}
        _ => return Err(format!("日期 {label} 的照片对已比较与跳过计数不自洽")),
    }
    if pairs.compute_failed_count != 0 {
        return Err(format!("日期 {label} 存在 {} 对计算失败", pairs.compute_failed_count));
    }
    let unavailable = total_pairs - comparable_pairs;
    if pairs.source_unavailable_count != unavailable {
        return Err(format!(
            "日期 {label} 的来源不可用对数与失败照片数不符：汇总 {}，应为 {unavailable}",
            pairs.source_unavailable_count
        ));
    }
    if pairs.diagnostics.len() > 8 {
        return Err(format!("日期 {label} 的照片对诊断超过 8 对"));
    }
    if pairs.diagnostics.len() as u64 > pairs.source_unavailable_count {
        return Err(format!("日期 {label} 的照片对诊断多于来源不可用对数"));
    }
    let mut diagnostic_pairs = BTreeSet::new();
    for diagnostic in &pairs.diagnostics {
        if diagnostic.first == diagnostic.second
            || !positions.contains_key(diagnostic.first.as_str())
            || !positions.contains_key(diagnostic.second.as_str())
        {
            return Err(format!("日期 {label} 的照片对诊断引用了无效照片"));
        }
        if diagnostic.reason.is_empty() {
            return Err(format!("日期 {label} 的照片对诊断缺少原因"));
        }
        if !failed_ids.contains(diagnostic.first.as_str()) && !failed_ids.contains(diagnostic.second.as_str()) {
            return Err(format!("日期 {label} 的来源不可用诊断未关联首次失败照片"));
        }
        let mut key = [diagnostic.first.as_str(), diagnostic.second.as_str()];
        key.sort_unstable();
        if !diagnostic_pairs.insert((key[0].to_string(), key[1].to_string())) {
            return Err(format!("日期 {label} 的照片对诊断重复"));
        }
    }
    Ok(())
}

fn is_unit(value: f64) -> bool {
    value.is_finite() && (0.0..=1.0).contains(&value)
}

fn day_label(day_key: &str) -> String {
    if day_key.is_empty() {
        "日期未知".to_string()
    } else {
        day_key.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ids::SessionId;
    use crate::models::{
        CaptureTime, FileKind, FileVersion, LibraryManifest, PairSummary, PhotoAnalysisSummary, PhotoFailure,
        PhotoQuality, SampleFrame, SourceFile, TimeSource,
    };
    use crate::review::GroupKind;

    fn version() -> FileVersion {
        FileVersion {
            device: 1,
            inode: 2,
            file_type: 0,
            byte_size: 30,
            modified: None,
            changed: None,
        }
    }

    fn jpeg(name: &str) -> SourceFile {
        SourceFile {
            path: format!("C:/trip/{name}"),
            relative_name: name.to_string(),
            kind: FileKind::Jpeg,
            version: version(),
            content_version: 4,
            pixel_width: 400,
            pixel_height: 300,
            exif_orientation: 1,
        }
    }

    fn captured(second: i32) -> CaptureTime {
        CaptureTime {
            source: TimeSource::JpegCapture,
            year: 2024,
            month: 6,
            day: 18,
            hour: 10,
            minute: 0,
            second,
            nanosecond: 0,
            utc_offset_minutes: Some(480),
        }
    }

    fn asset(id: &str, second: i32, sample: Option<SampleFrame>) -> PhotoAsset {
        PhotoAsset {
            id: id.to_string(),
            library_id: "lib".to_string(),
            display_name: id.to_string(),
            files: vec![jpeg(id)],
            captured: captured(second),
            sample,
        }
    }

    fn accepted_library(photos: Vec<PhotoAsset>, sample: bool) -> AcceptedLibrary {
        AcceptedLibrary {
            manifest: LibraryManifest {
                library_id: "lib".to_string(),
                name: "山野".to_string(),
                root: None,
                sample_id: sample.then(|| "sample".to_string()),
                time_zone_id: "Asia/Shanghai".to_string(),
                photos,
                warnings: Vec::new(),
            },
            revision: SessionId(3),
        }
    }

    fn request_for(library: &AcceptedLibrary) -> GroupingRequest {
        GroupingRequest {
            request_id: SessionId(9),
            library_id: library.manifest.library_id.clone(),
            manifest_revision: library.revision,
            root: library.manifest.root.clone(),
            photos: library.manifest.photos.clone(),
        }
    }

    fn quality() -> PhotoQuality {
        PhotoQuality {
            exposure_good: 0.5,
            median_luma: 0.4,
            active_cells: 8,
            sharpness: 0.2,
        }
    }

    fn summary(id: &str, analyzed: bool) -> PhotoAnalysisSummary {
        PhotoAnalysisSummary {
            photo_id: id.to_string(),
            analyzed,
            used_source: analyzed.then_some(SourceKind::Jpeg),
            source_width: if analyzed { 400 } else { 0 },
            source_height: if analyzed { 300 } else { 0 },
            keypoints: 12,
            weak_keypoints: 1,
            quality: quality(),
        }
    }

    fn empty_day(day_key: &str, ordered: &[&str], normal: Option<SnapshotGroup>, similar: Vec<SnapshotGroup>) -> DayGrouping {
        DayGrouping {
            day_key: day_key.to_string(),
            ordered_ids: ordered.iter().map(|id| (*id).to_string()).collect(),
            normal_group: normal,
            similar_groups: similar,
            time_fallback_count: 0,
            failures: Vec::new(),
            photo_summaries: None,
            pair_summary: None,
        }
    }

    fn bare_group(id: &str, kind: GroupKind, members: &[&str]) -> SnapshotGroup {
        SnapshotGroup {
            group_id: id.to_string(),
            kind,
            member_ids: members.iter().map(|id| (*id).to_string()).collect(),
            min_pair_score: None,
            min_pair_first: None,
            min_pair_second: None,
        }
    }

    fn snapshot(source: GroupingSource, days: Vec<DayGrouping>, analyzed: bool) -> GroupingSnapshot {
        GroupingSnapshot {
            request_id: SessionId(9),
            library_id: "lib".to_string(),
            manifest_revision: SessionId(3),
            source,
            days,
            algorithm_version: analyzed.then(|| "pickpick".to_string()),
            feature_fingerprint: analyzed.then(|| "feature".to_string()),
            evidence_fingerprint: analyzed.then(|| "evidence".to_string()),
            config_fingerprint: analyzed.then(|| "config".to_string()),
            selection_provenance: None,
        }
    }

    fn date_only_fixture() -> (AcceptedLibrary, GroupingRequest, GroupingSnapshot) {
        let photos = vec![asset("4138", 1, None), asset("4139", 2, None)];
        let library = accepted_library(photos, false);
        let request = request_for(&library);
        let members = ["4138", "4139"];
        let owned: Vec<String> = members.iter().map(|id| (*id).to_string()).collect();
        let normal = bare_group(
            &stable_group_id(GroupKind::Normal, "lib", "2024-06-18", &owned),
            GroupKind::Normal,
            &members,
        );
        let snap = snapshot(
            GroupingSource::DateOnly,
            vec![empty_day("2024-06-18", &members, Some(normal), Vec::new())],
            false,
        );
        (library, request, snap)
    }

    #[test]
    fn request_and_snapshot_accept_a_consistent_day() {
        let (library, request, snap) = date_only_fixture();
        assert!(validate_request(&request, &library, GroupingSource::DateOnly).is_ok());
        assert!(validate_snapshot(&snap, &request, &library, GroupingSource::DateOnly).is_ok());
    }

    #[test]
    fn request_failures_do_not_replace_snapshot() {
        let (library, request, snap) = date_only_fixture();
        let saved = snap.clone();
        let mut wrong_library = request.clone();
        wrong_library.library_id = "other".to_string();
        let error = validate_snapshot(&snap, &wrong_library, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("图库 ID"), "{error}");

        let mut wrong_revision = request.clone();
        wrong_revision.manifest_revision = SessionId(1);
        let error = validate_request(&wrong_revision, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("清单版本"), "{error}");

        let mut wrong_root = request.clone();
        wrong_root.root = Some(crate::models::RootIdentity {
            path: "C:/other".to_string(),
            device: 9,
            inode: 9,
        });
        let error = validate_request(&wrong_root, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("根目录"), "{error}");

        let mut reordered = request.clone();
        reordered.photos.swap(0, 1);
        let error = validate_request(&reordered, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("预览顺序"), "{error}");

        let mut bad_orientation = request.clone();
        bad_orientation.photos[0].files[0].exif_orientation = 9;
        let error = validate_request(&bad_orientation, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("方向无效"), "{error}");

        let mut no_files = request.clone();
        no_files.photos[0].files.clear();
        let error = validate_request(&no_files, &library, GroupingSource::Similarity).unwrap_err();
        assert!(error.contains("源文件数量"), "{error}");
        let mut empty_library = library.clone();
        empty_library.manifest.photos[0].files.clear();
        let empty_request = request_for(&empty_library);
        let error = validate_request(&empty_request, &empty_library, GroupingSource::Similarity).unwrap_err();
        assert!(error.contains("没有源文件"), "{error}");
        assert_eq!(snap, saved);
    }

    #[test]
    fn snapshot_failures_leave_the_previous_snapshot_in_place() {
        let (library, request, snap) = date_only_fixture();
        let mut current = snap.clone();
        let saved = current.clone();

        let mut duplicated = snap.clone();
        duplicated.days.push(duplicated.days[0].clone());
        let error = publish_if_valid(
            &mut current,
            duplicated,
            &request,
            &library,
            GroupingSource::DateOnly,
        )
        .unwrap_err();
        assert!(error.contains("日期数") || error.contains("日期重复"), "{error}");
        assert_eq!(current, saved);

        let mut short = snap.clone();
        short.days[0].similar_groups.push(bare_group("s", GroupKind::Similar, &["4138"]));
        short.days[0].normal_group = None;
        let error = validate_snapshot(&short, &request, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("相似组") || error.contains("成员数不足"), "{error}");

        let mut outsider = snap.clone();
        outsider.days[0].normal_group.as_mut().unwrap().member_ids = vec!["4138".to_string(), "9999".to_string()];
        outsider.days[0].normal_group.as_mut().unwrap().group_id = stable_group_id(
            GroupKind::Normal,
            "lib",
            "2024-06-18",
            &outsider.days[0].normal_group.as_ref().unwrap().member_ids,
        );
        let error = validate_snapshot(&outsider, &request, &library, GroupingSource::DateOnly).unwrap_err();
        assert!(error.contains("不属于日期") || error.contains("未覆盖"), "{error}");
        assert_eq!(current, saved);

        assert!(publish_if_valid(&mut current, snap, &request, &library, GroupingSource::DateOnly).is_ok());
        assert_eq!(current.request_id, SessionId(9));
    }

    #[test]
    fn similarity_snapshot_requires_core_fields_and_sample_follows_preset() {
        let photos = vec![asset("4138", 1, None), asset("4139", 2, None)];
        let library = accepted_library(photos, false);
        let request = request_for(&library);
        let similar = SnapshotGroup {
            group_id: "sim".to_string(),
            kind: GroupKind::Similar,
            member_ids: vec!["4138".to_string(), "4139".to_string()],
            min_pair_score: Some(0.8),
            min_pair_first: Some("4138".to_string()),
            min_pair_second: Some("4139".to_string()),
        };
        let day = DayGrouping {
            day_key: "2024-06-18".to_string(),
            ordered_ids: vec!["4138".to_string(), "4139".to_string()],
            normal_group: None,
            similar_groups: vec![similar],
            time_fallback_count: 0,
            failures: Vec::new(),
            photo_summaries: Some(vec![summary("4138", true), summary("4139", true)]),
            pair_summary: Some(PairSummary {
                total_pairs: 1,
                source_unavailable_count: 0,
                compute_failed_count: 0,
                diagnostics: Vec::new(),
                compared_pairs: Some(1),
                skipped_pairs: Some(0),
            }),
        };
        let snap = snapshot(GroupingSource::Similarity, vec![day], true);
        assert!(validate_snapshot(&snap, &request, &library, GroupingSource::Similarity).is_ok());

        let mut missing_fingerprint = snap.clone();
        missing_fingerprint.feature_fingerprint = None;
        let error = validate_snapshot(&missing_fingerprint, &request, &library, GroupingSource::Similarity).unwrap_err();
        assert!(error.contains("指纹"), "{error}");

        let mut failed = snap.clone();
        failed.days[0].photo_summaries.as_mut().unwrap()[1] = summary("4139", false);
        failed.days[0].failures.push(PhotoFailure {
            photo_id: "4139".to_string(),
            reason: "短边不足".to_string(),
        });
        let normal_members = vec!["4138".to_string(), "4139".to_string()];
        failed.days[0].normal_group = Some(bare_group(
            &stable_group_id(GroupKind::Normal, "lib", "2024-06-18", &normal_members),
            GroupKind::Normal,
            &["4138", "4139"],
        ));
        failed.days[0].similar_groups.clear();
        failed.days[0].pair_summary = Some(PairSummary {
            total_pairs: 1,
            source_unavailable_count: 1,
            compute_failed_count: 0,
            diagnostics: Vec::new(),
            compared_pairs: Some(0),
            skipped_pairs: Some(1),
        });
        assert!(validate_snapshot(&failed, &request, &library, GroupingSource::Similarity).is_ok());

        let sample_photos = vec![
            asset(
                "4138",
                1,
                Some(SampleFrame {
                    scene: "gate".to_string(),
                    frame: 1,
                    path: "gate-1".to_string(),
                }),
            ),
            asset(
                "4139",
                2,
                Some(SampleFrame {
                    scene: "gate".to_string(),
                    frame: 2,
                    path: "gate-2".to_string(),
                }),
            ),
        ];
        let sample_library = accepted_library(sample_photos, true);
        let sample_request = request_for(&sample_library);
        let members = vec!["4138".to_string(), "4139".to_string()];
        let preset_group = bare_group(
            &stable_group_id(GroupKind::Similar, "lib", "2024-06-18", &members),
            GroupKind::Similar,
            &["4138", "4139"],
        );
        let preset = snapshot(
            GroupingSource::Sample,
            vec![empty_day("2024-06-18", &["4138", "4139"], None, vec![preset_group])],
            false,
        );
        assert!(validate_snapshot(&preset, &sample_request, &sample_library, GroupingSource::Sample).is_ok());

        let third = asset(
            "4140",
            3,
            Some(SampleFrame {
                scene: "path".to_string(),
                frame: 1,
                path: "path-1".to_string(),
            }),
        );
        let mut three = sample_library.manifest.photos.clone();
        three.push(third);
        let three_library = accepted_library(three, true);
        let three_request = request_for(&three_library);
        let similar_members = vec!["4138".to_string(), "4140".to_string()];
        let normal_members = vec!["4139".to_string()];
        let wrong = snapshot(
            GroupingSource::Sample,
            vec![empty_day(
                "2024-06-18",
                &["4138", "4139", "4140"],
                Some(bare_group(
                    &stable_group_id(GroupKind::Normal, "lib", "2024-06-18", &normal_members),
                    GroupKind::Normal,
                    &["4139"],
                )),
                vec![bare_group(
                    &stable_group_id(GroupKind::Similar, "lib", "2024-06-18", &similar_members),
                    GroupKind::Similar,
                    &["4138", "4140"],
                )],
            )],
            false,
        );
        let error = validate_snapshot(&wrong, &three_request, &three_library, GroupingSource::Sample).unwrap_err();
        assert!(error.contains("预置场景"), "{error}");
    }
}
