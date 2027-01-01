// version: 1.2
// author: wilbur
// decription: 分析 C ABI 的配置指纹、链接状态、候选进度与分组结果

//! 找到 `pickpick_bridge.dll` 时，真实图库走 `pickpick_analyze_start`。
//! 没找到时返回错误码 6，不制造空的分组结果。

use std::collections::BTreeMap;

use pickpick_core::{
    partition_batches, stable_group_id, CaptureTime, DayGrouping, FileKind, GroupKind, GroupingSnapshot, GroupingSource,
    LibraryManifest, PairSummary, PhotoAnalysisSummary, PhotoFailure, PhotoQuality, SessionId, SnapshotGroup, SourceKind,
    TimeSource,
};
use pickpick_rules::BridgeCode;

pub const NATIVE_ANALYZE_LINKED: bool = cfg!(pickpick_native);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnalyzeStatus {
    pub linked: bool,
    pub code: u8,
    pub message: &'static str,
}

pub fn native_analyze_status() -> AnalyzeStatus {
    if NATIVE_ANALYZE_LINKED {
        AnalyzeStatus {
            linked: true,
            code: 0,
            message: "分析库已链入",
        }
    } else {
        AnalyzeStatus {
            linked: false,
            code: BridgeCode::Unclassified as u8,
            message: "C ABI 未链入。native/bridge 的 pickpick_analyze_start 需要 similarityCore 与 OpenCV，当前界面进程没有链接这份静态库。窗口和选片状态机可以编译运行；真实图库的相似度分析会停在失败页，不把空结果当成分析成功。",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AnalysisProgress {
    pub days: u64,
    pub photos: u64,
    pub pairs: u64,
    pub compared: u64,
    pub candidates: u64,
    pub skipped: u64,
    pub batches: u64,
    pub done: bool,
}

pub struct NativeAnalysis {
    #[cfg(pickpick_native)]
    handle: *mut PickpickAnalyzeHandle,
    #[cfg(not(pickpick_native))]
    _private: (),
}

#[allow(non_snake_case)]
pub fn analysisFingerprint() -> Option<String> {
    #[cfg(pickpick_native)]
    {
        let mut buffer = [0u8; 128];
        let status = unsafe { pickpickAnalysisFingerprint(buffer.as_mut_ptr().cast(), buffer.len()) };
        if status != 0 { return None; }
        let text = std::ffi::CStr::from_bytes_until_nul(&buffer).ok()?.to_str().ok()?;
        (!text.is_empty()).then(|| text.to_owned())
    }
    #[cfg(not(pickpick_native))]
    None
}

pub fn start_analysis(manifest: &LibraryManifest) -> Result<NativeAnalysis, String> {
    if !NATIVE_ANALYZE_LINKED {
        return Err(native_analyze_status().message.to_string());
    }
    start_linked(manifest)
}

impl NativeAnalysis {
    pub fn poll(&self) -> AnalysisProgress {
        poll_linked(self)
    }

    pub fn cancel(&self) {
        cancel_linked(self);
    }

    pub fn snapshot(&self, manifest: &LibraryManifest, request_id: SessionId, revision: SessionId) -> Result<GroupingSnapshot, String> {
        snapshot_linked(self, manifest, request_id, revision)
    }
}

#[cfg(not(pickpick_native))]
fn start_linked(_manifest: &LibraryManifest) -> Result<NativeAnalysis, String> {
    Err(native_analyze_status().message.to_string())
}

#[cfg(not(pickpick_native))]
fn poll_linked(_analysis: &NativeAnalysis) -> AnalysisProgress {
    AnalysisProgress::default()
}

#[cfg(not(pickpick_native))]
fn cancel_linked(_analysis: &NativeAnalysis) {}

#[cfg(not(pickpick_native))]
fn snapshot_linked(
    _analysis: &NativeAnalysis,
    _manifest: &LibraryManifest,
    _request_id: SessionId,
    _revision: SessionId,
) -> Result<GroupingSnapshot, String> {
    Err(native_analyze_status().message.to_string())
}

#[cfg(pickpick_native)]
mod linked {
    use super::*;

    pub fn start(manifest: &LibraryManifest) -> Result<NativeAnalysis, String> {
        let limit = pickpick_rules::BudgetLimits::current().analysis_bytes;
        let mut reserved = 12u64;
        for photo in &manifest.photos {
            reserved = reserved.saturating_add(8192).saturating_add(photo.id.len() as u64)
                .saturating_add(2 * manifest.library_id.len() as u64);
            for file in &photo.files {
                reserved = reserved.saturating_add(4 * (36 + file.path.len() as u64));
            }
            if reserved > limit {
                return Err("分析清单超过 1536 MiB 预算，请减少输入数量".to_string());
            }
        }
        let bytes = photo_list(manifest);
        let library = std::ffi::CString::new(manifest.library_id.as_str()).map_err(|_| "图库标识含有空字节".to_string())?;
        let handle = unsafe { pickpick_analyze_start(bytes.as_ptr(), bytes.len(), library.as_ptr()) };
        if handle.is_null() {
            return Err("分析没有启动".to_string());
        }
        Ok(NativeAnalysis { handle })
    }

    pub fn poll(analysis: &NativeAnalysis) -> AnalysisProgress {
        let mut progress = PickpickProgress::default();
        let (mut batches, mut candidates) = (0, 0);
        unsafe { pickpickAnalysisProgress(analysis.handle, &mut progress, &mut batches, &mut candidates) };
        AnalysisProgress {
            batches,
            candidates,
            skipped: progress.skipped_pairs,
            days: progress.days,
            photos: progress.photos,
            pairs: progress.pairs,
            compared: progress.compared_pairs,
            done: unsafe { pickpick_analyze_finished(analysis.handle) } != 0,
        }
    }

    pub fn cancel(analysis: &NativeAnalysis) {
        unsafe { pickpick_analyze_cancel(analysis.handle) };
    }

    pub fn snapshot(
        analysis: &NativeAnalysis,
        manifest: &LibraryManifest,
        request_id: SessionId,
        revision: SessionId,
    ) -> Result<GroupingSnapshot, String> {
        let mut result = PickpickAnalyzeResult::default();
        let code = unsafe { pickpick_analyze_wait(analysis.handle, &mut result) };
        if code == 3 || result.has_input_changes != 0 {
            let message = c_text(&result.message);
            return Err(if message.is_empty() { "输入已变化".to_string() } else { message });
        }
        if code != 0 && code != 5 {
            let message = c_text(&result.message);
            return Err(if message.is_empty() { format!("分析失败，错误码 {code}") } else { message });
        }
        let batches = partition_batches(&manifest.photos).map_err(|message| message)?;
        let mut produced = BTreeMap::new();
        let day_count = unsafe { pickpick_result_day_count(analysis.handle) };
        if code == 5 && day_count <= 0 {
            let message = c_text(&result.message);
            return Err(if message.is_empty() { "分析失败，没有分组结果".to_string() } else { message });
        }
        for day in 0..day_count {
            let key = copy_required(analysis.handle, |buffer, capacity| unsafe {
                pickpick_result_copy_day_key(analysis.handle, day, buffer, capacity)
            })?;
            produced.insert(key, day);
        }
        let mut days = Vec::new();
        for batch in &batches {
            let Some(day) = produced.remove(&batch.day_key) else {
                return Err(format!("分析结果缺少日期 {}", batch.day_key));
            };
            days.push(read_day(analysis.handle, day, &manifest.library_id, batch)?);
        }
        if !produced.is_empty() {
            return Err("分析结果含有清单之外的日期".to_string());
        }
        let algorithm_version = Some(copy_fingerprint(analysis.handle, 0)?);
        let feature_fingerprint = Some(copy_fingerprint(analysis.handle, 1)?);
        let evidence_fingerprint = Some(copy_fingerprint(analysis.handle, 2)?);
        let config_fingerprint = Some(copy_fingerprint(analysis.handle, 3)?);
        Ok(GroupingSnapshot {
            request_id,
            library_id: manifest.library_id.clone(),
            manifest_revision: revision,
            source: GroupingSource::Similarity,
            days,
            algorithm_version,
            feature_fingerprint,
            evidence_fingerprint,
            config_fingerprint,
            selection_provenance: None,
        })
    }

    fn read_day(
        handle: *mut PickpickAnalyzeHandle,
        day: i32,
        library_id: &str,
        batch: &pickpick_core::DayBatch,
    ) -> Result<DayGrouping, String> {
        let ordered_ids: Vec<String> = batch.photos.iter().map(|photo| photo.id.clone()).collect();
        let positions: BTreeMap<&str, usize> = ordered_ids.iter().enumerate().map(|(index, id)| (id.as_str(), index)).collect();
        let mut summaries = vec![None; ordered_ids.len()];
        let photo_count = unsafe { pickpick_result_photo_count(handle, day) };
        if photo_count < 0 {
            return Err("无法读取当日照片摘要".to_string());
        }
        for index in 0..photo_count {
            let id = copy_indexed(handle, |buffer, capacity| unsafe {
                pickpick_result_copy_photo_id(handle, day, index, buffer, capacity)
            })?;
            let Some(position) = positions.get(id.as_str()).copied() else {
                return Err(format!("摘要照片不在当日清单中：{id}"));
            };
            let mut raw = PickpickPhotoSummary::default();
            let code = unsafe { pickpick_result_copy_photo(handle, day, index, &mut raw) };
            if code != 0 {
                return Err(format!("无法读取照片摘要：{id}"));
            }
            summaries[position] = Some(PhotoAnalysisSummary {
                photo_id: id,
                analyzed: raw.analyzed != 0,
                used_source: if raw.analyzed == 0 { None } else { Some(source_kind(raw.used_source)?) },
                source_width: raw.source_width,
                source_height: raw.source_height,
                keypoints: raw.keypoints,
                weak_keypoints: raw.weak_keypoints,
                quality: PhotoQuality {
                    exposure_good: raw.exposure_good,
                    median_luma: raw.median_luma,
                    active_cells: raw.active_cells,
                    sharpness: raw.sharpness,
                },
            });
        }
        let photo_summaries = summaries
            .into_iter()
            .enumerate()
            .map(|(index, item)| item.ok_or_else(|| format!("缺少照片摘要：{}", ordered_ids[index])))
            .collect::<Result<Vec<_>, _>>()?;

        let mut failures = Vec::new();
        let failure_count = unsafe { pickpick_result_failure_count(handle, day) };
        for index in 0..failure_count {
            let mut id = [0u8; 256];
            let mut reason = [0u8; 512];
            let code = unsafe {
                pickpick_result_copy_failure(handle, day, index, id.as_mut_ptr().cast(), id.len(), reason.as_mut_ptr().cast(), reason.len())
            };
            if code != 0 {
                return Err("无法读取失败照片".to_string());
            }
            failures.push(PhotoFailure {
                photo_id: bytes_to_string(&id),
                reason: bytes_to_string(&reason),
            });
        }

        let similar_count = unsafe { pickpick_result_similar_count(handle, day) };
        let mut similar_groups = Vec::new();
        for group in 0..similar_count {
            let group_id = copy_indexed(handle, |buffer, capacity| unsafe {
                pickpick_result_copy_similar_id(handle, day, group, buffer, capacity)
            })?;
            let member_count = unsafe { pickpick_result_similar_member_count(handle, day, group) };
            let mut member_ids = Vec::new();
            for member in 0..member_count {
                member_ids.push(copy_indexed(handle, |buffer, capacity| unsafe {
                    pickpick_result_copy_similar_member(handle, day, group, member, buffer, capacity)
                })?);
            }
            member_ids.sort_by_key(|id| positions.get(id.as_str()).copied().unwrap_or(usize::MAX));
            let mut score = 0.0;
            let mut first = [0u8; 256];
            let mut second = [0u8; 256];
            let code = unsafe {
                pickpick_result_copy_similar_pair(
                    handle,
                    day,
                    group,
                    &mut score,
                    first.as_mut_ptr().cast(),
                    first.len(),
                    second.as_mut_ptr().cast(),
                    second.len(),
                )
            };
            if code != 0 {
                return Err(format!("无法读取相似组最低分：{group_id}"));
            }
            similar_groups.push(SnapshotGroup {
                group_id,
                kind: GroupKind::Similar,
                member_ids,
                min_pair_score: Some(score),
                min_pair_first: Some(bytes_to_string(&first)),
                min_pair_second: Some(bytes_to_string(&second)),
            });
        }
        similar_groups.sort_by_key(|group| positions.get(group.member_ids.first().map(String::as_str).unwrap_or("")).copied().unwrap_or(usize::MAX));

        let normal_count = unsafe { pickpick_result_normal_count(handle, day) };
        let normal_group = if normal_count <= 0 {
            None
        } else {
            let mut member_ids = Vec::new();
            for member in 0..normal_count {
                member_ids.push(copy_indexed(handle, |buffer, capacity| unsafe {
                    pickpick_result_copy_normal_member(handle, day, member, buffer, capacity)
                })?);
            }
            member_ids.sort_by_key(|id| positions.get(id.as_str()).copied().unwrap_or(usize::MAX));
            Some(SnapshotGroup {
                group_id: stable_group_id(GroupKind::Normal, library_id, &batch.day_key, &member_ids),
                kind: GroupKind::Normal,
                member_ids,
                min_pair_score: None,
                min_pair_first: None,
                min_pair_second: None,
            })
        };

        let photo_count = ordered_ids.len() as u64;
        let total_pairs = if photo_count >= 2 { photo_count * (photo_count - 1) / 2 } else { 0 };
        let mut compared = 0u64;
        let mut skipped = 0u64;
        let mut reported_total = 0u64;
        let count_code = unsafe { pickpick_result_pair_counts(handle, day, &mut reported_total, &mut compared, &mut skipped) };
        if count_code != 0 {
            return Err(format!("无法读取日期 {} 的照片对计数", batch.day_key));
        }
        if reported_total != total_pairs || compared.saturating_add(skipped) != reported_total {
            return Err(format!(
                "日期 {} 的照片对计数不一致：清单 {total_pairs}，返回 {reported_total}，已比较 {compared}，跳过 {skipped}",
                batch.day_key
            ));
        }
        let compute_failed = unsafe { pickpick_result_compute_failed_count(handle, day) };
        if compute_failed < 0 {
            return Err(format!("无法读取日期 {} 的计算失败对数", batch.day_key));
        }
        let fallback = unsafe { pickpick_result_time_fallback(handle, day) };
        if fallback < 0 || fallback != batch.time_fallback_count {
            return Err(format!(
                "日期 {} 的时间回退计数不一致：清单 {}，返回 {fallback}",
                batch.day_key, batch.time_fallback_count
            ));
        }
        let failed = photo_summaries.iter().filter(|item| !item.analyzed).count() as u64;
        let analyzed = photo_count - failed;
        let comparable = if analyzed >= 2 { analyzed * (analyzed - 1) / 2 } else { 0 };
        Ok(DayGrouping {
            day_key: batch.day_key.clone(),
            ordered_ids,
            normal_group,
            similar_groups,
            time_fallback_count: batch.time_fallback_count,
            failures,
            photo_summaries: Some(photo_summaries),
            pair_summary: Some(PairSummary {
                total_pairs,
                source_unavailable_count: total_pairs - comparable,
                compute_failed_count: compute_failed as u64,
                diagnostics: Vec::new(),
                compared_pairs: Some(compared),
                skipped_pairs: Some(skipped),
            }),
        })
    }

    fn source_kind(value: i32) -> Result<SourceKind, String> {
        match value {
            0 => Ok(SourceKind::Jpeg),
            1 => Ok(SourceKind::RawPreview),
            2 => Ok(SourceKind::RawDecode),
            _ => Err(format!("未知的图像来源 {value}")),
        }
    }

    fn copy_fingerprint(handle: *mut PickpickAnalyzeHandle, which: i32) -> Result<String, String> {
        copy_required(handle, |buffer, capacity| unsafe { pickpick_result_copy_fingerprint(handle, which, buffer, capacity) })
    }

    fn copy_required(handle: *mut PickpickAnalyzeHandle, copy: impl Fn(*mut i8, usize) -> i32) -> Result<String, String> {
        let _ = handle;
        let mut buffer = [0u8; 128];
        let code = copy(buffer.as_mut_ptr().cast(), buffer.len());
        if code != 0 {
            return Err("分析结果里的文本不完整".to_string());
        }
        Ok(bytes_to_string(&buffer))
    }

    fn copy_indexed(handle: *mut PickpickAnalyzeHandle, copy: impl Fn(*mut i8, usize) -> i32) -> Result<String, String> {
        copy_required(handle, copy)
    }

    fn bytes_to_string(bytes: &[u8]) -> String {
        let end = bytes.iter().position(|byte| *byte == 0).unwrap_or(bytes.len());
        String::from_utf8_lossy(&bytes[..end]).into_owned()
    }

    fn c_text(bytes: &[u8]) -> String {
        bytes_to_string(bytes)
    }
}

#[cfg(pickpick_native)]
fn start_linked(manifest: &LibraryManifest) -> Result<NativeAnalysis, String> {
    linked::start(manifest)
}

#[cfg(pickpick_native)]
fn poll_linked(analysis: &NativeAnalysis) -> AnalysisProgress {
    linked::poll(analysis)
}

#[cfg(pickpick_native)]
fn cancel_linked(analysis: &NativeAnalysis) {
    linked::cancel(analysis);
}

#[cfg(pickpick_native)]
fn snapshot_linked(
    analysis: &NativeAnalysis,
    manifest: &LibraryManifest,
    request_id: SessionId,
    revision: SessionId,
) -> Result<GroupingSnapshot, String> {
    linked::snapshot(analysis, manifest, request_id, revision)
}

#[cfg(pickpick_native)]
impl Drop for NativeAnalysis {
    fn drop(&mut self) {
        unsafe { pickpick_analyze_release(self.handle) };
        self.handle = std::ptr::null_mut();
    }
}

fn photo_list(manifest: &LibraryManifest) -> Vec<u8> {
    let mut bytes = Vec::new();
    bytes.extend_from_slice(&0x3150504Bu32.to_le_bytes());
    bytes.extend_from_slice(&1u32.to_le_bytes());
    bytes.extend_from_slice(&(manifest.photos.len() as u32).to_le_bytes());
    for photo in &manifest.photos {
        write_text(&mut bytes, &photo.id);
        write_time(&mut bytes, &photo.captured);
        bytes.extend_from_slice(&(photo.files.len() as u32).to_le_bytes());
        for file in &photo.files {
            write_text(&mut bytes, &file.path);
            let raw = u32::from(file.kind == FileKind::Raw);
            bytes.extend_from_slice(&raw.to_le_bytes());
            bytes.extend_from_slice(&file.version.byte_size.to_le_bytes());
            bytes.extend_from_slice(&file.content_version.to_le_bytes());
            bytes.extend_from_slice(&file.pixel_width.to_le_bytes());
            bytes.extend_from_slice(&file.pixel_height.to_le_bytes());
            bytes.extend_from_slice(&file.exif_orientation.to_le_bytes());
        }
    }
    bytes
}

fn write_text(bytes: &mut Vec<u8>, text: &str) {
    bytes.extend_from_slice(&(text.len() as u32).to_le_bytes());
    bytes.extend_from_slice(text.as_bytes());
}

fn write_time(bytes: &mut Vec<u8>, captured: &CaptureTime) {
    for value in [captured.year, captured.month, captured.day, captured.hour, captured.minute, captured.second, captured.nanosecond] {
        bytes.extend_from_slice(&value.to_le_bytes());
    }
    match captured.utc_offset_minutes {
        Some(minutes) => {
            bytes.extend_from_slice(&1i32.to_le_bytes());
            bytes.extend_from_slice(&minutes.to_le_bytes());
        }
        None => {
            bytes.extend_from_slice(&0i32.to_le_bytes());
            bytes.extend_from_slice(&0i32.to_le_bytes());
        }
    }
    let source = match captured.source {
        TimeSource::RawCapture => 0u32,
        TimeSource::JpegCapture => 1,
        TimeSource::OtherMetadata => 2,
        TimeSource::FileModified => 3,
        TimeSource::Missing => 4,
    };
    bytes.extend_from_slice(&source.to_le_bytes());
}

#[cfg(pickpick_native)]
#[repr(C)]
struct PickpickProgress {
    days: u64,
    photos: u64,
    pairs: u64,
    compared_pairs: u64,
    skipped_pairs: u64,
    sequence: u64,
}

#[cfg(pickpick_native)]
impl Default for PickpickProgress {
    fn default() -> Self {
        Self { days: 0, photos: 0, pairs: 0, compared_pairs: 0, skipped_pairs: 0, sequence: 0 }
    }
}

#[cfg(pickpick_native)]
#[repr(C)]
struct PickpickAnalyzeResult {
    code: i32,
    has_input_changes: i32,
    message: [u8; 512],
}

#[cfg(pickpick_native)]
impl Default for PickpickAnalyzeResult {
    fn default() -> Self {
        Self { code: 0, has_input_changes: 0, message: [0; 512] }
    }
}

#[cfg(pickpick_native)]
#[repr(C)]
#[derive(Clone, Copy)]
struct PickpickPhotoSummary {
    analyzed: i32,
    used_source: i32,
    source_width: i32,
    source_height: i32,
    keypoints: i32,
    weak_keypoints: i32,
    exposure_good: f64,
    median_luma: f64,
    active_cells: i32,
    sharpness: f64,
}

#[cfg(pickpick_native)]
impl Default for PickpickPhotoSummary {
    fn default() -> Self {
        Self {
            analyzed: 0,
            used_source: -1,
            source_width: 0,
            source_height: 0,
            keypoints: 0,
            weak_keypoints: 0,
            exposure_good: 0.0,
            median_luma: 0.0,
            active_cells: 0,
            sharpness: 0.0,
        }
    }
}

#[cfg(pickpick_native)]
enum PickpickAnalyzeHandle {}

#[cfg(pickpick_native)]
extern "C" {
    fn pickpick_analyze_start(photo_list: *const u8, photo_list_bytes: usize, library_id: *const i8) -> *mut PickpickAnalyzeHandle;
    fn pickpick_analyze_cancel(handle: *mut PickpickAnalyzeHandle);
    fn pickpickAnalysisFingerprint(buffer: *mut i8, capacity: usize) -> i32;
    fn pickpickAnalysisProgress(handle: *mut PickpickAnalyzeHandle, out: *mut PickpickProgress, batches: *mut u64, candidates: *mut u64) -> i32;
    fn pickpick_analyze_finished(handle: *const PickpickAnalyzeHandle) -> i32;
    fn pickpick_analyze_wait(handle: *mut PickpickAnalyzeHandle, out: *mut PickpickAnalyzeResult) -> i32;
    fn pickpick_analyze_release(handle: *mut PickpickAnalyzeHandle);
    fn pickpick_result_day_count(handle: *const PickpickAnalyzeHandle) -> i32;
    fn pickpick_result_copy_day_key(handle: *const PickpickAnalyzeHandle, day: i32, buffer: *mut i8, capacity: usize) -> i32;
    fn pickpick_result_photo_count(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_copy_photo_id(handle: *const PickpickAnalyzeHandle, day: i32, index: i32, buffer: *mut i8, capacity: usize) -> i32;
    fn pickpick_result_copy_photo(handle: *const PickpickAnalyzeHandle, day: i32, index: i32, out: *mut PickpickPhotoSummary) -> i32;
    fn pickpick_result_pair_counts(handle: *const PickpickAnalyzeHandle, day: i32, total: *mut u64, compared: *mut u64, skipped: *mut u64) -> i32;
    fn pickpick_result_compute_failed_count(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_time_fallback(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_similar_count(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_copy_similar_id(handle: *const PickpickAnalyzeHandle, day: i32, group: i32, buffer: *mut i8, capacity: usize) -> i32;
    fn pickpick_result_copy_similar_pair(
        handle: *const PickpickAnalyzeHandle,
        day: i32,
        group: i32,
        score: *mut f64,
        first: *mut i8,
        first_capacity: usize,
        second: *mut i8,
        second_capacity: usize,
    ) -> i32;
    fn pickpick_result_similar_member_count(handle: *const PickpickAnalyzeHandle, day: i32, group: i32) -> i32;
    fn pickpick_result_copy_similar_member(
        handle: *const PickpickAnalyzeHandle,
        day: i32,
        group: i32,
        member: i32,
        buffer: *mut i8,
        capacity: usize,
    ) -> i32;
    fn pickpick_result_normal_count(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_copy_normal_member(handle: *const PickpickAnalyzeHandle, day: i32, member: i32, buffer: *mut i8, capacity: usize) -> i32;
    fn pickpick_result_failure_count(handle: *const PickpickAnalyzeHandle, day: i32) -> i32;
    fn pickpick_result_copy_failure(
        handle: *const PickpickAnalyzeHandle,
        day: i32,
        index: i32,
        photo_id: *mut i8,
        photo_id_capacity: usize,
        reason: *mut i8,
        reason_capacity: usize,
    ) -> i32;
    fn pickpick_result_copy_fingerprint(handle: *const PickpickAnalyzeHandle, which: i32, buffer: *mut i8, capacity: usize) -> i32;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn analyze_status_matches_the_link() {
        let status = native_analyze_status();
        assert_eq!(status.linked, NATIVE_ANALYZE_LINKED);
        if NATIVE_ANALYZE_LINKED {
            assert_eq!(status.code, 0);
        } else {
            assert_eq!(status.code, 6);
            assert!(status.message.contains("C ABI"));
        }
    }

    #[test]
    fn photo_list_starts_with_kpp1() {
        let manifest = LibraryManifest {
            library_id: "lib".to_string(),
            name: "相册".to_string(),
            root: None,
            sample_id: None,
            time_zone_id: "+08:00".to_string(),
            photos: Vec::new(),
            warnings: Vec::new(),
        };
        let bytes = photo_list(&manifest);
        assert_eq!(&bytes[0..4], &0x3150504Bu32.to_le_bytes());
        assert_eq!(&bytes[4..8], &1u32.to_le_bytes());
        assert_eq!(&bytes[8..12], &0u32.to_le_bytes());
    }
}
