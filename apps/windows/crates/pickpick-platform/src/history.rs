// version: 1.0
// author: wilbur
// decription: Windows 图库清单指纹、分析历史文件与最近列表
#![allow(non_snake_case)]

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use pickpick_core::{
    FileInstant, GroupingSource, HistoryEntry, HistoryFile, HistoryProgressRecord, HistorySnapshotRecord, LibraryManifest,
};
use sha2::{Digest, Sha256};
use windows_sys::Win32::Foundation::SYSTEMTIME;
use windows_sys::Win32::System::SystemInformation::GetLocalTime;

use crate::{DirectoryIdentity, TrackedSource};

const MAX_RECENT_ENTRIES: usize = 12;

pub fn historyDir() -> Result<PathBuf, String> {
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from)
        .filter(|path| path.is_absolute()).ok_or("本机应用数据目录不可用")?;
    Ok(base.join("pickpick").join("analysis-history"))
}

pub fn localTimeLabel() -> String {
    let mut now = SYSTEMTIME { wYear: 0, wMonth: 0, wDayOfWeek: 0, wDay: 0, wHour: 0, wMinute: 0, wSecond: 0, wMilliseconds: 0 };
    unsafe { GetLocalTime(&mut now) };
    format!("{:04}-{:02}-{:02} {:02}:{:02}", now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute)
}

fn feedText(hasher: &mut Sha256, value: &str) {
    hasher.update((value.len() as u64).to_le_bytes());
    hasher.update(value.as_bytes());
}

fn feedInstant(hasher: &mut Sha256, instant: Option<FileInstant>) {
    match instant {
        Some(value) => {
            hasher.update([1]);
            hasher.update(value.seconds.to_le_bytes());
            hasher.update(value.nanoseconds.to_le_bytes());
        }
        None => hasher.update([0]),
    }
}

pub fn manifestFingerprint(manifest: &LibraryManifest, root: &DirectoryIdentity, sources: &[TrackedSource]) -> String {
    let mut hasher = Sha256::new();
    feedText(&mut hasher, &root.final_path);
    hasher.update(root.volume_serial.to_le_bytes());
    hasher.update(root.file_id.to_le_bytes());
    feedText(&mut hasher, &manifest.library_id);
    feedText(&mut hasher, &manifest.time_zone_id);
    hasher.update((manifest.photos.len() as u64).to_le_bytes());
    for photo in &manifest.photos {
        feedText(&mut hasher, &photo.id);
        feedText(&mut hasher, &photo.display_name);
        let captured = photo.captured;
        hasher.update([captured.source as u8]);
        for value in [captured.year, captured.month, captured.day, captured.hour, captured.minute, captured.second, captured.nanosecond] {
            hasher.update(value.to_le_bytes());
        }
        hasher.update(captured.utc_offset_minutes.unwrap_or(i32::MIN).to_le_bytes());
        hasher.update((photo.files.len() as u64).to_le_bytes());
        for file in &photo.files {
            feedText(&mut hasher, &file.relative_name);
            hasher.update([file.kind as u8]);
            hasher.update(file.content_version.to_le_bytes());
            hasher.update(file.pixel_width.to_le_bytes());
            hasher.update(file.pixel_height.to_le_bytes());
            hasher.update(file.exif_orientation.to_le_bytes());
        }
    }
    hasher.update((sources.len() as u64).to_le_bytes());
    for source in sources {
        feedText(&mut hasher, &source.photo_id);
        feedText(&mut hasher, &source.relative_name);
        hasher.update(source.identity.volume_serial.to_le_bytes());
        hasher.update(source.identity.file_id.to_le_bytes());
        hasher.update(source.byte_size.to_le_bytes());
        feedInstant(&mut hasher, source.modified);
        feedInstant(&mut hasher, source.changed);
        hasher.update(source.number_of_links.to_le_bytes());
    }
    format!("{:x}", hasher.finalize())
}

fn validLibraryId(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
}

fn recordPath(libraryId: &str, extension: &str) -> Result<PathBuf, String> {
    if !validLibraryId(libraryId) { return Err("图库标识无效".into()); }
    Ok(historyDir()?.join(format!("{libraryId}.{extension}")))
}

pub fn loadHistoryIndex() -> Vec<HistoryEntry> {
    let Ok(dir) = historyDir() else { return Vec::new() };
    let Ok(entries) = readHistory::<Vec<HistoryEntry>>(&dir.join("index.bin")) else { return Vec::new() };
    if entries.len() > MAX_RECENT_ENTRIES || entries.iter().any(|item| {
        !validLibraryId(&item.libraryId) || !Path::new(&item.displayPath).is_absolute() || item.photoCount == 0
    }) {
        return Vec::new();
    }
    entries
}

pub fn rememberAnalysis(entry: HistoryEntry) -> Result<Vec<HistoryEntry>, String> {
    if !validLibraryId(&entry.libraryId) { return Err("图库标识无效".into()); }
    let mut entries = loadHistoryIndex();
    if entries.first() == Some(&entry) { return Ok(entries); }
    entries.retain(|item| item.libraryId != entry.libraryId);
    entries.insert(0, entry);
    entries.truncate(MAX_RECENT_ENTRIES);
    writeHistory(&historyDir()?.join("index.bin"), &entries)?;
    Ok(entries)
}

pub fn loadSnapshotHistory(libraryId: &str) -> Option<HistorySnapshotRecord> {
    let record = readHistory::<HistorySnapshotRecord>(&recordPath(libraryId, "snap").ok()?).ok()?;
    (record.snapshot.library_id == libraryId).then_some(record)
}

pub fn storeSnapshotHistory(record: &HistorySnapshotRecord) -> Result<(), String> {
    if record.snapshot.source != GroupingSource::Similarity || record.snapshot.selection_provenance.is_some()
        || record.snapshot.days.iter().all(|day| day.failures.len() == day.ordered_ids.len()) {
        return Err("只能保存完整的相似度分析结果".into());
    }
    writeHistory(&recordPath(&record.snapshot.library_id, "snap")?, record)
}

pub fn loadProgressHistory(libraryId: &str) -> Result<Option<HistoryProgressRecord>, String> {
    let path = recordPath(libraryId, "prog")?;
    if !path.try_exists().map_err(|error| error.to_string())? { return Ok(None); }
    let record = readHistory::<HistoryProgressRecord>(&path)?;
    if record.libraryId != libraryId { return Err("挑选进度所属的图库不匹配".into()); }
    Ok(Some(record))
}

pub fn storeProgressHistory(record: &HistoryProgressRecord) -> Result<(), String> {
    writeHistory(&recordPath(&record.libraryId, "prog")?, record)
}

fn readHistory<T: HistoryFile>(path: &Path) -> Result<T, String> {
    let file = File::open(path).map_err(|error| error.to_string())?;
    let meta = file.metadata().map_err(|error| error.to_string())?;
    if !meta.is_file() || meta.len() > T::LIMIT as u64 { return Err("历史文件无效或过大".into()); }
    let mut bytes = Vec::new();
    file.take(T::LIMIT as u64 + 1).read_to_end(&mut bytes).map_err(|error| error.to_string())?;
    T::fromBytes(&bytes).map_err(str::to_owned)
}

fn writeHistory<T: HistoryFile>(path: &Path, record: &T) -> Result<(), String> {
    let bytes = record.toBytes()?;
    let dir = path.parent().ok_or("分析历史目录缺失")?;
    fs::create_dir_all(dir).map_err(|error| error.to_string())?;
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos();
    let temp = path.with_extension(format!("{}.{}.tmp", std::process::id(), nonce));
    let mut file = OpenOptions::new().write(true).create_new(true).open(&temp).map_err(|error| error.to_string())?;
    file.write_all(&bytes).and_then(|_| file.sync_all()).map_err(|error| error.to_string())?;
    drop(file);
    fs::rename(temp, path).map_err(|error| error.to_string())
}
