// version: 1.0
// author: wilbur
// decription: 顶层扫描、句柄身份与复核

//! 只用 `FindFirstFileEx` 扫顶层。跳过 `.`、`..`、点开头、隐藏、系统、重解析点。
//! 读内容走已经打开的句柄，避免枚举之后路径被换成别的对象。

use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;

use pickpick_core::{
    library_id, photo_id, FileKind, LibraryManifest, PhotoAsset, RootIdentity, ScanWarning, SourceFile,
};
use pickpick_rules::{file_class, pair_file_names, FileClass, LogicalPhoto};
use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_FILE_NOT_FOUND, ERROR_IO_PENDING, ERROR_PATH_NOT_FOUND, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, FindClose, FindFirstFileExW, FindNextFileW, GetFileInformationByHandleEx, GetFinalPathNameByHandleW,
    ReadFile, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_SYSTEM,
    FILE_BASIC_INFO, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_FLAG_OVERLAPPED, FILE_GENERIC_READ,
    FILE_ID_INFO, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_STANDARD_INFO, OPEN_EXISTING,
    FindExInfoBasic, FindExSearchNameMatch, FIND_FIRST_EX_LARGE_FETCH, FileBasicInfo, FileIdInfo, FileStandardInfo,
};
use windows_sys::Win32::System::IO::{GetOverlappedResult, OVERLAPPED};

use crate::failure::{failure, input_changed, ChangeScope, InputChange, PlatformError};
use crate::identity::{content_version, file_version, DirectoryIdentity, FileIdentity};
use crate::time::{filetime_to_instant, read_mapped_clock, read_rw2_capture, read_source_clock, resolve_capture_time, ImportZone, SourceClock};

const VOLUME_NAME_DOS: u32 = 0;
const VOLUME_NAME_GUID: u32 = 1;
const FULL_READ_LIMIT: u64 = 128 << 20;
const RW2_HEADER_BYTES: u64 = 16 << 10;
const PREFIX_READ: u64 = 16 << 20;
// 映射不可用时仍按原有读取上限约束并发内存。
const SCAN_INPUT_BYTES: u64 = 1024 << 20;
const METADATA_READERS: usize = (SCAN_INPUT_BYTES / (2 * FULL_READ_LIMIT)) as usize;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EntryClass {
    Skip,
    Ignore,
    DirectoryWithPhotoName,
    File,
}

pub fn classify_entry(name: &str, attributes: u32) -> EntryClass {
    if name.is_empty() || name == "." || name == ".." || name.starts_with('.') {
        return EntryClass::Skip;
    }
    if attributes & FILE_ATTRIBUTE_HIDDEN != 0
        || attributes & FILE_ATTRIBUTE_SYSTEM != 0
        || attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
    {
        return EntryClass::Skip;
    }
    let supported = file_class(name).is_some();
    if attributes & FILE_ATTRIBUTE_DIRECTORY != 0 {
        if supported {
            EntryClass::DirectoryWithPhotoName
        } else {
            EntryClass::Ignore
        }
    } else if supported {
        EntryClass::File
    } else {
        EntryClass::Ignore
    }
}

#[derive(Clone, Debug)]
pub struct ScanOptions {
    pub zone: ImportZone,
    pub cancel: Option<Arc<AtomicBool>>,
}

impl ScanOptions {
    pub fn with_zone(zone: ImportZone) -> Self {
        Self { zone, cancel: None }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrackedSource {
    pub photo_id: String,
    pub relative_name: String,
    pub identity: FileIdentity,
    pub byte_size: u64,
    pub modified: Option<pickpick_core::FileInstant>,
    pub changed: Option<pickpick_core::FileInstant>,
    pub number_of_links: u32,
    pub content_version: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScannedLibrary {
    pub manifest: LibraryManifest,
    pub root: DirectoryIdentity,
    pub sources: Vec<TrackedSource>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ObservedSource {
    pub relative_name: String,
    pub identity: FileIdentity,
    pub byte_size: u64,
    pub modified: Option<pickpick_core::FileInstant>,
    pub changed: Option<pickpick_core::FileInstant>,
    pub number_of_links: u32,
    pub is_reparse: bool,
    pub is_regular_file: bool,
    pub exists: bool,
    pub readable: bool,
}

pub fn import_folder(picker: crate::dialog::FolderPicker, options: &ScanOptions) -> Result<Option<ScannedLibrary>, PlatformError> {
    match picker()? {
        Some(path) => scan_directory(&path, options).map(Some),
        None => Ok(None),
    }
}

pub fn scan_directory(path: &Path, options: &ScanOptions) -> Result<ScannedLibrary, PlatformError> {
    scan_directory_with_progress(path, options, |_, _| {})
}

pub fn scan_directory_with_progress(
    path: &Path, options: &ScanOptions, mut progress: impl FnMut(usize, Option<usize>),
) -> Result<ScannedLibrary, PlatformError> {
    check_cancel(options)?;
    let open_path = extended_path(path)?;
    let root_handle = open_root(&open_path)?;
    let root = directory_identity(&root_handle, &open_path).map_err(|code| map_root_error(code, "无法读取文件夹身份"))?;
    if root_is_reparse(&root_handle) {
        return Err(failure(2, "所选位置是重解析点，不能作为图库根目录"));
    }
    if !root_is_directory(&root_handle) {
        return Err(failure(2, "所选位置不是文件夹"));
    }
    let mut warnings = Vec::new();
    let opened = enumerate_children(&root, options, &mut warnings, &mut progress)?;
    check_cancel(options)?;
    let root_after_handle = match open_directory(&open_path) {
        Ok(handle) => handle,
        Err(code) if is_resource(code) => return Err(failure(4, format!("根目录无法打开：系统资源不足（{code}）"))),
        Err(_) => {
            return Err(input_changed(
                "输入已变化：根目录",
                vec![InputChange {
                    library_id: library_id(&root.final_path),
                    scope: ChangeScope::Root,
                }],
            ));
        }
    };
    let root_after = directory_identity(&root_after_handle, &open_path).map_err(|_| {
        input_changed(
            "输入已变化：根目录",
            vec![InputChange {
                library_id: library_id(&root.final_path),
                scope: ChangeScope::Root,
            }],
        )
    })?;
    if !same_directory(&root, &root_after) {
        return Err(input_changed(
            "输入已变化：根目录",
            vec![InputChange {
                library_id: library_id(&root.final_path),
                scope: ChangeScope::Root,
            }],
        ));
    }
    assemble(root, opened, warnings, options.zone)
}

pub fn verify_library(library: &ScannedLibrary) -> Result<(), PlatformError> {
    verify_library_with_progress(library, |_| true)
}

pub fn verify_library_with_progress(
    library: &ScannedLibrary, mut progress: impl FnMut(usize) -> bool,
) -> Result<(), PlatformError> {
    let root = read_directory_identity(&library.root.open_path).map_err(|error| root_read_error(library, error))?;
    let mut observed = Vec::with_capacity(library.sources.len());
    for source in &library.sources {
        observed.push(read_observed(&library.root.open_path, &source.relative_name, FILE_GENERIC_READ)?);
        if !progress(observed.len()) { return Err(failure(1, "已取消复核")); }
    }
    verify_against(library, &root, &observed)?;
    let again = read_directory_identity(&library.root.open_path).map_err(|error| root_read_error(library, error))?;
    verify_against(library, &again, &observed)
}

pub fn verify_against(
    library: &ScannedLibrary,
    observed_root: &DirectoryIdentity,
    observed: &[ObservedSource],
) -> Result<(), PlatformError> {
    if !same_directory(&library.root, observed_root) {
        return Err(input_changed(
            "输入已变化：根目录",
            vec![InputChange {
                library_id: library.manifest.library_id.clone(),
                scope: ChangeScope::Root,
            }],
        ));
    }
    let mut changes = Vec::new();
    let mut reasons = Vec::new();
    let mut by_name = HashMap::with_capacity(observed.len());
    for item in observed {
        by_name.entry(item.relative_name.as_str()).or_insert(item);
    }
    for source in &library.sources {
        let Some(facts) = by_name.get(source.relative_name.as_str()) else {
            reasons.push(format!("{} 文件已不存在", source.relative_name));
            changes.push(source_change(library, source));
            continue;
        };
        let reason = if !facts.exists {
            Some(format!("{} 文件已不存在", source.relative_name))
        } else if !facts.readable {
            Some(format!("{} 无法读取", source.relative_name))
        } else if facts.is_reparse {
            Some(format!("{} 路径是重解析点", source.relative_name))
        } else if !facts.is_regular_file {
            Some(format!("{} 不是普通文件", source.relative_name))
        } else if facts.identity != source.identity
            || facts.byte_size != source.byte_size
            || facts.modified != source.modified
            || facts.changed != source.changed
        {
            Some(format!("{} 文件版本属性已变化", source.relative_name))
        } else {
            None
        };
        if let Some(reason) = reason {
            reasons.push(reason);
            changes.push(source_change(library, source));
        }
    }
    if changes.is_empty() {
        return Ok(());
    }
    let detail = if reasons.len() == 1 {
        reasons[0].clone()
    } else {
        format!("{} 等 {} 处", reasons[0], reasons.len())
    };
    Err(input_changed(format!("输入已变化：{detail}"), changes))
}

fn source_change(library: &ScannedLibrary, source: &TrackedSource) -> InputChange {
    InputChange {
        library_id: library.manifest.library_id.clone(),
        scope: ChangeScope::Source {
            photo_id: source.photo_id.clone(),
            relative_name: source.relative_name.clone(),
            content_version: source.content_version,
        },
    }
}

struct OpenedFile {
    name: String,
    class: FileClass,
    identity: FileIdentity,
    byte_size: u64,
    modified: Option<pickpick_core::FileInstant>,
    changed: Option<pickpick_core::FileInstant>,
    number_of_links: u32,
    clock: SourceClock,
    display_path: String,
}

fn assemble(
    root: DirectoryIdentity,
    files: Vec<OpenedFile>,
    mut warnings: Vec<ScanWarning>,
    zone: ImportZone,
) -> Result<ScannedLibrary, PlatformError> {
    let names: Vec<&str> = files.iter().map(|file| file.name.as_str()).collect();
    let mut located: HashMap<&str, &OpenedFile> = HashMap::with_capacity(files.len());
    for file in &files {
        located.entry(file.name.as_str()).or_insert(file);
    }
    let paired = pair_file_names(&names);
    for warning in paired.warnings {
        warnings.push(ScanWarning {
            name: warning.stem,
            reason: warning.message,
        });
    }
    warnings.sort_by(|left, right| left.name.cmp(&right.name).then_with(|| left.reason.cmp(&right.reason)));
    let library = library_id(&root.final_path);
    let mut photos = Vec::new();
    let mut sources = Vec::new();
    for photo in paired.photos {
        let built = build_photo(&library, &photo, &located, zone);
        for file_name in &photo.file_names {
            let opened = located.get(file_name.as_str()).copied().expect("paired name");
            sources.push(TrackedSource {
                photo_id: built.id.clone(),
                relative_name: opened.name.clone(),
                identity: opened.identity,
                byte_size: opened.byte_size,
                modified: opened.modified,
                changed: opened.changed,
                number_of_links: opened.number_of_links,
                content_version: content_version(opened.identity, opened.byte_size, opened.modified, opened.changed),
            });
        }
        photos.push(built);
    }
    let manifest = LibraryManifest {
        library_id: library,
        name: leaf(&root.display_path),
        root: Some(RootIdentity {
            path: root.final_path.clone(),
            device: root.volume_serial,
            inode: root.file_id as u64,
        }),
        sample_id: None,
        time_zone_id: zone.format_id(),
        photos,
        warnings,
    };
    Ok(ScannedLibrary {
        manifest,
        root,
        sources,
    })
}

pub fn refresh_directory(open_path: &str) -> Result<DirectoryIdentity, PlatformError> {
    read_directory_identity(open_path).map_err(|code| failure(6, format!("无法读取文件夹身份（{code}）")))
}

pub fn probe_trash_child(root: &DirectoryIdentity, relative_name: &str) -> Result<crate::trash::TrashObservation, PlatformError> {
    probe_child(root, relative_name, FILE_GENERIC_READ)
}

/// Query identity even when a transient sharing restriction prevents reading pixels.
/// Display and review still open a separate read handle before decoding.
pub fn probe_image_child(root: &DirectoryIdentity, relative_name: &str) -> Result<crate::trash::TrashObservation, PlatformError> {
    probe_child(root, relative_name, FILE_READ_ATTRIBUTES)
}

fn probe_child(root: &DirectoryIdentity, relative_name: &str, access: u32) -> Result<crate::trash::TrashObservation, PlatformError> {
    let parent = refresh_directory(&root.open_path)?;
    if !crate::trash::is_direct_child(relative_name) {
        return Ok(missing_trash_child(relative_name, parent.identity()));
    }
    let observed = read_observed(&root.open_path, relative_name, access)?;
    Ok(crate::trash::TrashObservation {
        relative_name: relative_name.to_string(),
        identity: observed.identity,
        parent: parent.identity(),
        byte_size: observed.byte_size,
        modified: observed.modified,
        changed: observed.changed,
        number_of_links: observed.number_of_links,
        is_reparse: observed.is_reparse,
        is_regular_file: observed.is_regular_file,
        exists: observed.exists,
    })
}

fn missing_trash_child(relative_name: &str, parent: FileIdentity) -> crate::trash::TrashObservation {
    crate::trash::TrashObservation {
        relative_name: relative_name.to_string(),
        identity: FileIdentity {
            volume_serial: 0,
            file_id: 0,
        },
        parent,
        byte_size: 0,
        modified: None,
        changed: None,
        number_of_links: 0,
        is_reparse: false,
        is_regular_file: false,
        exists: false,
    }
}

fn build_photo(
    library: &str,
    photo: &LogicalPhoto,
    files: &HashMap<&str, &OpenedFile>,
    zone: ImportZone,
) -> PhotoAsset {
    let mut source_files = Vec::new();
    let mut clocks = Vec::new();
    for name in &photo.file_names {
        let opened = files.get(name.as_str()).copied().expect("paired name");
        let version = file_version(opened.identity, opened.byte_size, opened.modified, opened.changed);
        let content = content_version(opened.identity, opened.byte_size, opened.modified, opened.changed);
        let kind = match opened.class {
            FileClass::Jpeg => FileKind::Jpeg,
            FileClass::Raw => FileKind::Raw,
            FileClass::Other => FileKind::Other,
        };
        clocks.push(opened.clock.clone());
        source_files.push(SourceFile {
            path: opened.display_path.clone(),
            relative_name: opened.name.clone(),
            kind,
            version,
            content_version: content,
            pixel_width: i32::try_from(opened.clock.width).unwrap_or(i32::MAX),
            pixel_height: i32::try_from(opened.clock.height).unwrap_or(i32::MAX),
            exif_orientation: 0,
        });
    }
    let id = photo_id(library, &photo.file_names);
    PhotoAsset {
        id,
        library_id: library.to_string(),
        display_name: photo.display_name.clone(),
        files: source_files,
        captured: resolve_capture_time(&clocks, zone),
        sample: None,
    }
}

fn enumerate_children(
    root: &DirectoryIdentity,
    options: &ScanOptions,
    warnings: &mut Vec<ScanWarning>,
    progress: &mut impl FnMut(usize, Option<usize>),
) -> Result<Vec<OpenedFile>, PlatformError> {
    let pattern = join_extended(&root.open_path, "*");
    let wide = wide_path(&pattern);
    let mut data: windows_sys::Win32::Storage::FileSystem::WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
    let find = unsafe {
        FindFirstFileExW(
            wide.as_ptr(),
            FindExInfoBasic,
            (&mut data as *mut windows_sys::Win32::Storage::FileSystem::WIN32_FIND_DATAW).cast(),
            FindExSearchNameMatch,
            std::ptr::null(),
            FIND_FIRST_EX_LARGE_FETCH,
        )
    };
    if find == INVALID_HANDLE_VALUE {
        let error = unsafe { GetLastError() };
        if error == ERROR_FILE_NOT_FOUND {
            return Ok(Vec::new());
        }
        return Err(map_root_error(error, "无法枚举顶层文件"));
    }
    let find = FindGuard(find);
    let mut names = Vec::new();
    let mut entries = 0;
    loop {
        check_cancel(options)?;
        let name = wide_text(&data.cFileName);
        if name != "." && name != ".." {
            entries += 1;
            progress(entries, None);
        }
        match classify_entry(&name, data.dwFileAttributes) {
            EntryClass::Skip | EntryClass::Ignore => {}
            EntryClass::DirectoryWithPhotoName => warnings.push(ScanWarning {
                name,
                reason: "不是普通文件".to_string(),
            }),
            EntryClass::File => names.push(name),
        }
        let more = unsafe { FindNextFileW(find.0, &mut data) };
        if more == 0 {
            let error = unsafe { GetLastError() };
            if error != ERROR_NO_MORE_FILES {
                return Err(map_root_error(error, "枚举顶层文件中断"));
            }
            break;
        }
    }
    drop(find);
    progress(0, Some(names.len()));
    open_metadata(root, &names, options, warnings, progress)
}

fn open_metadata(
    root: &DirectoryIdentity,
    names: &[String],
    options: &ScanOptions,
    warnings: &mut Vec<ScanWarning>,
    progress: &mut impl FnMut(usize, Option<usize>),
) -> Result<Vec<OpenedFile>, PlatformError> {
    let next = AtomicUsize::new(0);
    // 并行读取仍按目录枚举顺序交付，避免文件名配对受调度顺序影响。
    let mut files = Vec::with_capacity(names.len());
    files.resize_with(names.len(), || None);
    std::thread::scope(|scope| {
        let (sender, receiver) = std::sync::mpsc::sync_channel(METADATA_READERS);
        let mut jobs = Vec::new();
        for _ in 0..METADATA_READERS.min(names.len()) {
            let sender = sender.clone();
            let next = &next;
            jobs.push(scope.spawn(move || {
                while check_cancel(options).is_ok() {
                    let index = next.fetch_add(1, Ordering::Relaxed);
                    let Some(name) = names.get(index) else { break; };
                    if sender.send((index, open_child(root, name))).is_err() { break; }
                }
            }));
        }
        drop(sender);
        let mut done = 0;
        for (index, item) in receiver {
            check_cancel(options)?;
            match item {
                Ok(file) => files[index] = Some(file),
                Err(OpenError::Resource(message)) => return Err(failure(4, message)),
                Err(OpenError::Skip(reason)) => warnings.push(ScanWarning { name: names[index].clone(), reason }),
            }
            done += 1;
            progress(done, Some(names.len()));
        }
        for job in jobs {
            job.join().map_err(|_| failure(4, "读取元数据的线程中断"))?;
        }
        check_cancel(options)
    })?;
    Ok(files.into_iter().flatten().collect())
}

struct FindGuard(HANDLE);

impl Drop for FindGuard {
    fn drop(&mut self) {
        unsafe { FindClose(self.0) };
    }
}

enum OpenError {
    Resource(String),
    Skip(String),
}

fn open_child(root: &DirectoryIdentity, name: &str) -> Result<OpenedFile, OpenError> {
    let open_path = join_extended(&root.open_path, name);
    let handle = open_file(&open_path, FILE_GENERIC_READ).map_err(|error| classify_open(error, "打开"))?;
    let basic = file_info::<FILE_BASIC_INFO>(&handle, FileBasicInfo).map_err(|error| classify_open(error, "属性"))?;
    if basic.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(OpenError::Skip("路径是重解析点".to_string()));
    }
    let standard = file_info::<FILE_STANDARD_INFO>(&handle, FileStandardInfo).map_err(|error| classify_open(error, "大小"))?;
    if standard.Directory != 0 {
        return Err(OpenError::Skip("不是普通文件".to_string()));
    }
    let id = file_info::<FILE_ID_INFO>(&handle, FileIdInfo).map_err(|error| classify_open(error, "身份"))?;
    let identity = FileIdentity::from_bytes(id.VolumeSerialNumber, &id.FileId.Identifier);
    let byte_size = u64::try_from(standard.EndOfFile).unwrap_or(0);
    let modified = filetime_to_instant(basic.LastWriteTime);
    let changed = filetime_to_instant(basic.ChangeTime);
    let class = file_class(name).ok_or_else(|| OpenError::Skip("不支持的图片格式".to_string()))?;
    let kind = match class {
        FileClass::Jpeg => FileKind::Jpeg,
        FileClass::Raw => FileKind::Raw,
        FileClass::Other => FileKind::Other,
    };
    let extension = name.rsplit_once('.').map(|(_, extension)| extension).unwrap_or("");
    let clock = read_metadata(&handle, byte_size, kind, extension, modified).map_err(|error| classify_open(error, "读取"))?;
    Ok(OpenedFile {
        name: name.to_string(),
        class,
        identity,
        byte_size,
        modified,
        changed,
        number_of_links: standard.NumberOfLinks,
        clock,
        display_path: join_display(&root.display_path, name),
    })
}

fn read_observed(root_open: &str, name: &str, access: u32) -> Result<ObservedSource, PlatformError> {
    let open_path = join_extended(root_open, name);
    let handle = match open_file(&open_path, access) {
        Ok(handle) => handle,
        Err(error) if is_resource(error) => return Err(failure(4, format!("{name}：系统资源不足（{error}）"))),
        Err(_) => {
            return Ok(ObservedSource {
                relative_name: name.to_string(),
                identity: FileIdentity { volume_serial: 0, file_id: 0 },
                byte_size: 0,
                modified: None,
                changed: None,
                number_of_links: 0,
                is_reparse: false,
                is_regular_file: false,
                exists: false,
                readable: false,
            });
        }
    };
    let basic = file_info::<FILE_BASIC_INFO>(&handle, FileBasicInfo).map_err(|error| failure(6, format!("{name}：无法读取属性（{error}）")))?;
    let standard = file_info::<FILE_STANDARD_INFO>(&handle, FileStandardInfo).map_err(|error| failure(6, format!("{name}：无法读取大小（{error}）")))?;
    let id = file_info::<FILE_ID_INFO>(&handle, FileIdInfo).map_err(|error| failure(6, format!("{name}：无法读取身份（{error}）")))?;
    Ok(ObservedSource {
        relative_name: name.to_string(),
        identity: FileIdentity::from_bytes(id.VolumeSerialNumber, &id.FileId.Identifier),
        byte_size: u64::try_from(standard.EndOfFile).unwrap_or(0),
        modified: filetime_to_instant(basic.LastWriteTime),
        changed: filetime_to_instant(basic.ChangeTime),
        number_of_links: standard.NumberOfLinks,
        is_reparse: basic.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0,
        is_regular_file: standard.Directory == 0,
        exists: true,
        readable: true,
    })
}

fn open_root(open_path: &str) -> Result<OwnedHandle, PlatformError> {
    match open_directory(open_path) {
        Ok(handle) => Ok(handle),
        Err(code) if is_resource(code) => Err(failure(4, format!("无法打开文件夹：系统资源不足（{code}）"))),
        Err(code) if code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND => {
            Err(failure(2, format!("所选位置不是文件夹：{open_path}（{code}）")))
        }
        Err(code) => Err(failure(6, format!("无法打开文件夹（{code}）"))),
    }
}

fn read_directory_identity(open_path: &str) -> Result<DirectoryIdentity, u32> {
    let handle = open_directory(open_path)?;
    directory_identity(&handle, open_path)
}

fn open_directory(open_path: &str) -> Result<OwnedHandle, u32> {
    let wide = wide_path(open_path);
    let handle = unsafe {
        CreateFileW(
            wide.as_ptr(),
            FILE_GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(unsafe { GetLastError() });
    }
    Ok(OwnedHandle(handle))
}

fn open_file(open_path: &str, access: u32) -> Result<OwnedHandle, u32> {
    let wide = wide_path(open_path);
    let handle = unsafe {
        CreateFileW(
            wide.as_ptr(),
            access,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_OVERLAPPED,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        Err(unsafe { GetLastError() })
    } else {
        Ok(OwnedHandle(handle))
    }
}

fn directory_identity(handle: &OwnedHandle, open_path: &str) -> Result<DirectoryIdentity, u32> {
    let id = file_info::<FILE_ID_INFO>(handle, FileIdInfo)?;
    let guid = final_path(handle.0, VOLUME_NAME_GUID)?;
    let display = final_path(handle.0, VOLUME_NAME_DOS)
        .map(|path| strip_extended(&path))
        .unwrap_or_else(|_| strip_extended(&guid));
    Ok(DirectoryIdentity {
        final_path: guid,
        open_path: open_path.to_string(),
        display_path: display,
        volume_serial: id.VolumeSerialNumber,
        file_id: u128::from_le_bytes(id.FileId.Identifier),
    })
}

fn root_is_reparse(handle: &OwnedHandle) -> bool {
    file_info::<FILE_BASIC_INFO>(handle, FileBasicInfo)
        .map(|info| info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0)
        .unwrap_or(false)
}

fn root_is_directory(handle: &OwnedHandle) -> bool {
    file_info::<FILE_STANDARD_INFO>(handle, FileStandardInfo)
        .map(|info| info.Directory != 0)
        .unwrap_or(false)
}

fn file_info<T>(handle: &OwnedHandle, class: i32) -> Result<T, u32> {
    let mut info = unsafe { std::mem::zeroed() };
    let ok = unsafe {
        GetFileInformationByHandleEx(
            handle.0,
            class,
            &mut info as *mut T as *mut _,
            std::mem::size_of::<T>() as u32,
        )
    };
    if ok == 0 {
        Err(unsafe { GetLastError() })
    } else {
        Ok(info)
    }
}

fn final_path(handle: HANDLE, flags: u32) -> Result<String, u32> {
    let mut buffer = vec![0u16; 512];
    loop {
        let wrote = unsafe { GetFinalPathNameByHandleW(handle, buffer.as_mut_ptr(), buffer.len() as u32, flags) };
        if wrote == 0 {
            return Err(unsafe { GetLastError() });
        }
        if (wrote as usize) < buffer.len() {
            return Ok(wide_slice(&buffer[..wrote as usize]));
        }
        buffer.resize(wrote as usize + 1, 0);
    }
}

fn read_metadata(
    handle: &OwnedHandle, byte_size: u64, kind: FileKind, extension: &str, modified: Option<pickpick_core::FileInstant>,
) -> Result<SourceClock, u32> {
    let wanted = if byte_size > FULL_READ_LIMIT { PREFIX_READ } else { byte_size };
    if kind == FileKind::Raw && extension.eq_ignore_ascii_case("rw2") && wanted > RW2_HEADER_BYTES {
        let header = read_for_metadata(handle, RW2_HEADER_BYTES)?;
        if let Some(clock) = read_rw2_capture(&header, modified) { return Ok(clock); }
    }
    if wanted >= 64 * 1024 {
        if let Some(clock) = read_mapped_clock(handle.0, wanted as usize, kind, extension, modified) { return Ok(clock); }
    }
    let bytes = read_for_metadata(handle, wanted)?;
    Ok(read_source_clock(&bytes, kind, extension, modified))
}

fn read_for_metadata(handle: &OwnedHandle, wanted: u64) -> Result<Vec<u8>, u32> {
    if wanted == 0 {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    out.try_reserve_exact(wanted as usize).map_err(|_| 8u32)?;
    out.resize(wanted as usize, 0);
    let mut filled = 0usize;
    while filled < out.len() {
        let chunk = (out.len() - filled).min(1 << 20);
        let read = read_at(handle.0, filled as u64, &mut out[filled..filled + chunk])?;
        if read == 0 {
            out.truncate(filled);
            break;
        }
        filled += read;
    }
    out.truncate(filled);
    Ok(out)
}

fn read_at(handle: HANDLE, offset: u64, buffer: &mut [u8]) -> Result<usize, u32> {
    let mut overlapped = unsafe { std::mem::zeroed::<OVERLAPPED>() };
    overlapped.Anonymous.Anonymous.Offset = offset as u32;
    overlapped.Anonymous.Anonymous.OffsetHigh = (offset >> 32) as u32;
    let mut read = 0u32;
    let ok = unsafe {
        ReadFile(
            handle,
            buffer.as_mut_ptr().cast(),
            buffer.len() as u32,
            &mut read,
            &mut overlapped,
        )
    };
    if ok == 0 {
        let error = unsafe { GetLastError() };
        if error == ERROR_IO_PENDING {
            let waited = unsafe { GetOverlappedResult(handle, &mut overlapped, &mut read, 1) };
            if waited == 0 {
                let error = unsafe { GetLastError() };
                if error == ERROR_HANDLE_EOF {
                    return Ok(read as usize);
                }
                return Err(error);
            }
        } else if error == ERROR_HANDLE_EOF {
            return Ok(read as usize);
        } else {
            return Err(error);
        }
    }
    Ok(read as usize)
}

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe { CloseHandle(self.0) };
        }
    }
}

fn classify_open(error: u32, stage: &str) -> OpenError {
    if is_resource(error) {
        OpenError::Resource(format!("系统资源不足（{stage}，{error}）"))
    } else {
        OpenError::Skip(format!("无法读取（{stage}，{error}）"))
    }
}

fn is_resource(error: u32) -> bool {
    matches!(error, 4 | 8 | 14 | 1450)
}

fn map_root_error(error: u32, action: &str) -> PlatformError {
    if is_resource(error) {
        failure(4, format!("{action}：系统资源不足（{error}）"))
    } else {
        failure(6, format!("{action}（{error}）"))
    }
}

fn root_read_error(library: &ScannedLibrary, error: u32) -> PlatformError {
    if error == 4 || is_resource(error) {
        failure(4, format!("根目录无法打开：系统资源不足（{error}）"))
    } else {
        input_changed(
            "输入已变化：根目录",
            vec![InputChange {
                library_id: library.manifest.library_id.clone(),
                scope: ChangeScope::Root,
            }],
        )
    }
}

fn same_directory(left: &DirectoryIdentity, right: &DirectoryIdentity) -> bool {
    normalize_path(&left.final_path) == normalize_path(&right.final_path)
        && left.volume_serial == right.volume_serial
        && left.file_id == right.file_id
}

fn normalize_path(path: &str) -> String {
    let mut text = path.replace('/', "\\");
    while text.len() > 3 && text.ends_with('\\') {
        text.pop();
    }
    text.to_ascii_lowercase()
}

fn check_cancel(options: &ScanOptions) -> Result<(), PlatformError> {
    if options.cancel.as_ref().is_some_and(|flag| flag.load(Ordering::Relaxed)) {
        Err(failure(1, "已取消"))
    } else {
        Ok(())
    }
}

fn extended_path(path: &Path) -> Result<String, PlatformError> {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|error| failure(6, format!("无法取得当前目录：{error}")))?
            .join(path)
    };
    let mut text = path_to_text(&absolute);
    if text.starts_with("\\\\?\\") {
        return Ok(text);
    }
    if let Some(rest) = text.strip_prefix("\\\\") {
        text = format!("\\\\?\\UNC\\{rest}");
    } else {
        text = format!("\\\\?\\{text}");
    }
    Ok(text)
}

fn path_to_text(path: &Path) -> String {
    path.to_string_lossy().replace('/', "\\")
}

fn strip_extended(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("\\\\?\\UNC\\") {
        format!("\\\\{rest}")
    } else if let Some(rest) = path.strip_prefix("\\\\?\\") {
        rest.to_string()
    } else {
        path.to_string()
    }
}

fn join_extended(root: &str, name: &str) -> String {
    if root.ends_with('\\') {
        format!("{root}{name}")
    } else {
        format!("{root}\\{name}")
    }
}

fn join_display(root: &str, name: &str) -> String {
    join_extended(root, name)
}

fn leaf(path: &str) -> String {
    path.trim_end_matches('\\')
        .rsplit('\\')
        .next()
        .unwrap_or(path)
        .to_string()
}

fn wide_path(path: &str) -> Vec<u16> {
    OsStr::new(path).encode_wide().chain(std::iter::once(0)).collect()
}

fn wide_text(chars: &[u16]) -> String {
    let end = chars.iter().position(|value| *value == 0).unwrap_or(chars.len());
    String::from_utf16_lossy(&chars[..end])
}

fn wide_slice(chars: &[u16]) -> String {
    String::from_utf16_lossy(chars)
}

const ERROR_NO_MORE_FILES: u32 = 18;
const ERROR_HANDLE_EOF: u32 = 38;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::time::{jpeg_with_original, raw_with_original, Container};
    use std::path::PathBuf;
    use crate::trash::{execute_recycle, TrashObservation, TrashRoot, TrashTarget};
    use pickpick_core::TimeSource;
    use pickpick_rules::BridgeCode;
    use std::fs;
    use std::sync::atomic::AtomicU64;

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new() -> Self {
            let mut path = std::env::temp_dir();
            let tick = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            path.push(format!("pickpick-w5-{}-{}", std::process::id(), tick));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn set_attributes(path: &Path, attributes: u32) {
        let wide = wide_path(&path_to_text(path));
        let ok = unsafe { windows_sys::Win32::Storage::FileSystem::SetFileAttributesW(wide.as_ptr(), attributes) };
        assert_ne!(ok, 0, "SetFileAttributes {}", unsafe { GetLastError() });
    }

    #[test]
    fn classify_skips_dot_hidden_system_and_reparse() {
        assert_eq!(classify_entry(".", 0), EntryClass::Skip);
        assert_eq!(classify_entry("..", 0), EntryClass::Skip);
        assert_eq!(classify_entry(".secret.JPG", 0), EntryClass::Skip);
        assert_eq!(classify_entry("hidden.JPG", FILE_ATTRIBUTE_HIDDEN), EntryClass::Skip);
        assert_eq!(classify_entry("system.JPG", FILE_ATTRIBUTE_SYSTEM), EntryClass::Skip);
        assert_eq!(classify_entry("link.JPG", FILE_ATTRIBUTE_REPARSE_POINT), EntryClass::Skip);
        assert_eq!(classify_entry("notes.txt", 0), EntryClass::Ignore);
        assert_eq!(classify_entry("nested", FILE_ATTRIBUTE_DIRECTORY), EntryClass::Ignore);
        assert_eq!(classify_entry("folder.JPG", FILE_ATTRIBUTE_DIRECTORY), EntryClass::DirectoryWithPhotoName);
        assert_eq!(classify_entry("Rose.JPG", 0), EntryClass::File);
        assert_eq!(classify_entry("rose.RW2", 0), EntryClass::File);
    }

    #[test]
    fn top_level_scan_pairs_and_keeps_raw_time() {
        let dir = TempDir::new();
        fs::write(dir.0.join("Rose.JPG"), jpeg_with_original("2020:01:02 03:04:05", None, None)).unwrap();
        fs::write(dir.0.join("rose.RW2"), raw_with_original(Container::Rw2, "2024:06:18 10:00:05")).unwrap();
        fs::write(dir.0.join("notes.txt"), b"no").unwrap();
        fs::write(dir.0.join(".secret.JPG"), b"hidden-name").unwrap();
        fs::create_dir(dir.0.join("nested")).unwrap();
        fs::write(dir.0.join("nested").join("inside.JPG"), b"deep").unwrap();
        fs::write(dir.0.join("hidden.JPG"), b"hidden").unwrap();
        set_attributes(&dir.0.join("hidden.JPG"), FILE_ATTRIBUTE_HIDDEN);
        fs::write(dir.0.join("system.JPG"), b"system").unwrap();
        set_attributes(&dir.0.join("system.JPG"), FILE_ATTRIBUTE_SYSTEM);
        fs::create_dir(dir.0.join("folder.JPG")).unwrap();
        let link = dir.0.join("linked.JPG");
        let linked = std::os::windows::fs::symlink_file(dir.0.join("Rose.JPG"), &link).is_ok();

        let options = ScanOptions::with_zone(ImportZone::fixed(480));
        let scanned = scan_directory(&dir.0, &options).unwrap();
        assert_eq!(scanned.manifest.photos.len(), 1);
        let photo = &scanned.manifest.photos[0];
        assert_eq!(photo.display_name, "Rose.JPG");
        assert_eq!(photo.files.len(), 2);
        assert_eq!(photo.captured.source, TimeSource::RawCapture);
        assert_eq!(photo.captured.day_key(), "2024-06-18");
        assert_eq!(photo.captured.hour, 10);
        assert_eq!(photo.id, photo_id(&scanned.manifest.library_id, &["Rose.JPG", "rose.RW2"]));
        assert_eq!(scanned.manifest.library_id, library_id(&scanned.root.final_path));
        assert!(scanned.root.final_path.to_ascii_lowercase().contains("volume{"));
        assert!(!scanned.root.display_path.starts_with("\\\\?\\"));
        assert!(scanned.manifest.warnings.iter().any(|warning| warning.name == "folder.JPG"));
        assert!(scanned.manifest.warnings.iter().all(|warning| warning.name != "hidden.JPG"));
        assert!(scanned.manifest.photos.iter().all(|photo| photo.files.iter().all(|file| file.relative_name != "inside.JPG")));
        if linked {
            assert!(scanned.sources.iter().all(|source| source.relative_name != "linked.JPG"));
        }
        assert!(scanned.sources.iter().all(|source| source.identity.volume_serial != 0 && source.identity.file_id != 0));
        assert_eq!(scanned.sources[0].identity.volume_serial, scanned.root.volume_serial);
        let again = scan_directory(&dir.0, &options).unwrap();
        assert_eq!(again.root.file_id, scanned.root.file_id);
        assert_eq!(again.sources[0].identity, scanned.sources[0].identity);
        verify_library(&scanned).unwrap();

        let jpeg = scanned.sources.iter().find(|source| source.relative_name == "Rose.JPG").unwrap();
        fs::write(dir.0.join("Rose.JPG"), b"changed-bytes").unwrap();
        let changed = verify_library(&scanned).unwrap_err();
        assert_eq!(changed.code, BridgeCode::InputChanged as u8);
        assert!(changed.message.contains("输入已变化"));
        match &changed.input_changes[0].scope {
            ChangeScope::Source { relative_name, content_version, .. } => {
                assert_eq!(relative_name, "Rose.JPG");
                assert_eq!(*content_version, jpeg.content_version);
            }
            ChangeScope::Root => panic!("expected a source change"),
        }

        let cancel = Arc::new(AtomicBool::new(true));
        let cancelled = scan_directory(
            &dir.0,
            &ScanOptions {
                zone: ImportZone::fixed(0),
                cancel: Some(cancel),
            },
        )
        .unwrap_err();
        assert_eq!(cancelled.code, 1);

    }

    #[test]
    fn replacement_import_scans_the_chosen_folder() {
        let dir = TempDir::new();
        fs::write(dir.0.join("only.PNG"), b"png").unwrap();
        let path = dir.0.clone();
        // `FolderPicker` is a function pointer, so the path has to be process-global for this test.
        set_import_path(path);
        let imported = import_folder(import_fixed_path, &ScanOptions::with_zone(ImportZone::fixed(0)))
            .unwrap()
            .unwrap();
        assert_eq!(imported.manifest.photos.len(), 1);
        assert_eq!(imported.manifest.photos[0].files[0].kind, FileKind::Other);
        assert_eq!(imported.manifest.photos[0].captured.source, TimeSource::FileModified);
        assert!(!imported.manifest.photos[0].captured.day_key().is_empty());
    }

    static IMPORT_PATH: std::sync::Mutex<Option<PathBuf>> = std::sync::Mutex::new(None);

    fn set_import_path(path: PathBuf) {
        *IMPORT_PATH.lock().unwrap() = Some(path);
    }

    fn import_fixed_path() -> Result<Option<PathBuf>, PlatformError> {
        Ok(IMPORT_PATH.lock().unwrap().clone())
    }

    #[test]
    fn scanned_hard_link_rejects_recycle_without_ifile_operation() {
        let dir = TempDir::new();
        let first = dir.0.join("plain.JPG");
        fs::write(&first, b"same-bytes").unwrap();
        fs::hard_link(&first, dir.0.join("plain-link.JPG")).unwrap();
        let scanned = scan_directory(&dir.0, &ScanOptions::with_zone(ImportZone::fixed(0))).unwrap();
        assert!(scanned.sources.iter().all(|source| source.number_of_links > 1));
        let root = TrashRoot {
            identity: scanned.root.identity(),
        };
        let targets: Vec<TrashTarget> = scanned
            .sources
            .iter()
            .map(|source| TrashTarget {
                photo_id: source.photo_id.clone(),
                display_name: source.relative_name.clone(),
                relative_name: source.relative_name.clone(),
                path: join_display(&scanned.root.display_path, &source.relative_name),
                identity: source.identity,
                byte_size: source.byte_size,
                modified: source.modified,
                changed: source.changed,
                checked: true,
                still_deleted: true,
                liked: false,
            })
            .collect();
        let observed: Vec<TrashObservation> = scanned
            .sources
            .iter()
            .map(|source| TrashObservation {
                relative_name: source.relative_name.clone(),
                identity: source.identity,
                parent: scanned.root.identity(),
                byte_size: source.byte_size,
                modified: source.modified,
                changed: source.changed,
                number_of_links: source.number_of_links,
                is_reparse: false,
                is_regular_file: true,
                exists: true,
            })
            .collect();
        let mut calls = 0;
        let result = execute_recycle(&root, &targets, &scanned.root.identity(), &observed, |_| {
            calls += 1;
            crate::trash::TrashMoveEffect::Moved { recycle_path: None }
        });
        assert_eq!(calls, 0);
        assert!(result.preflight_failure.unwrap().contains("硬链接"));
        assert!(result.files.iter().all(|file| !file.status.is_moved()));
    }
}
