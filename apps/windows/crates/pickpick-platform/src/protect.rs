// version: 1.2
// author: wilbur
// decription: 副本回收、暂存原件与手动恢复记录

//! 只把同卷副本交给 Shell。回收凭据核实并落盘后，才用已持有的原件句柄
//! 同卷、禁止覆盖地移入保护目录。应用放回只归位这份暂存原件。
//! 私有目录挡不住同一用户的其他进程，不能当成绝对隔离。
//! 对账只读日志和现场，不自动续删，也不根据不可信记录搬动路径。

use std::fs;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ffi::c_void;

use pickpick_core::{FileInstant, TrashFileStatus};
use sha2::{Digest, Sha256};
use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, LocalFree, ERROR_ALREADY_EXISTS, ERROR_FILE_NOT_FOUND, ERROR_INVALID_NAME,
    ERROR_SHARING_VIOLATION,
    HANDLE, INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Security::{
    EqualSid, GetAclInformation, GetAce, GetSecurityDescriptorControl, GetTokenInformation, ACE_HEADER,
    ACL_SIZE_INFORMATION, AclSizeInformation, DACL_SECURITY_INFORMATION, SECURITY_ATTRIBUTES, SE_DACL_PROTECTED,
    TOKEN_QUERY, TOKEN_USER, TokenUser,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SE_FILE_OBJECT,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows_sys::Win32::Storage::FileSystem::{
    CreateDirectoryW, CreateFileW, FlushFileBuffers, GetDiskFreeSpaceExW, GetDriveTypeW, GetFileInformationByHandleEx,
    GetFinalPathNameByHandleW, GetVolumeInformationW, GetVolumePathNamesForVolumeNameW, MoveFileExW, ReadFile,
    SetFileInformationByHandle, SetFilePointerEx, WriteFile, CREATE_NEW, FILE_ATTRIBUTE_NORMAL,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_BASIC_INFO, FILE_BEGIN, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_FLAG_WRITE_THROUGH, FILE_GENERIC_READ, FILE_GENERIC_WRITE, FILE_ID_INFO,
    FILE_RENAME_INFO, FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_STANDARD_INFO, FILE_WRITE_DATA, MOVEFILE_REPLACE_EXISTING,
    MOVEFILE_WRITE_THROUGH, OPEN_EXISTING, DELETE, FileBasicInfo, FileIdInfo, FileRenameInfo, FileRenameInfoEx,
    FileStandardInfo,
};
use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_RT_REG_DWORD};
use windows_sys::Win32::UI::Shell::{SHQueryRecycleBinW, SHQUERYRBINFO, ShellExecuteW};
use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

use pickpick_rules::{post_delete_succeeded, TSF_DELETE_RECYCLE_IF_POSSIBLE};

use crate::identity::{DirectoryIdentity, FileIdentity};
use crate::shell_trash::{shell_recycle_verified_copy, CopyExpectation, ShellCopyOutcome};
use crate::time::filetime_to_instant;

const DRIVE_FIXED: u32 = 3;
const FILE_READ_ONLY_VOLUME: u32 = 0x0008_0000;
const SDDL_REVISION_1: u32 = 1;

#[link(name = "advapi32")]
extern "system" {
    fn SystemFunction036(buffer: *mut u8, length: u32) -> u8;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopAfter {
    RunToEnd,
    AfterIntent,
    AfterCopied,
    BeforeShell,
    AfterShell,
    BeforeOriginalRename,
    AfterStagedFiles(u32),
    BeforeRestore,
    AfterRestore,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProtectTarget {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub identity: FileIdentity,
    pub byte_size: u64,
    pub modified: Option<FileInstant>,
    pub changed: Option<FileInstant>,
    pub content_version: u64,
}

#[derive(Clone, Debug)]
pub struct ProtectRequest {
    pub token: String,
    pub library_id: String,
    pub day_key: String,
    pub root: DirectoryIdentity,
    pub targets: Vec<ProtectTarget>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProtectFileReport {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub status: TrashFileStatus,
    pub stage: String,
    pub staged_path: String,
    pub recycle_parsing: String,
    pub work_dir: String,
    pub restore_dir: String,
    pub byte_size: u64,
    pub sha256: String,
    pub pre_flags: u32,
    pub post_hr: i32,
    pub note: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProtectReport {
    pub operation_token: String,
    pub files: Vec<ProtectFileReport>,
    pub protect_dir: String,
    pub space_bytes: u64,
    pub notice: String,
    pub disk_changed: bool,
}

pub fn new_token() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    let ok = unsafe { SystemFunction036(bytes.as_mut_ptr(), bytes.len() as u32) };
    if ok == 0 {
        return Err("无法生成不可预测的操作标识".to_string());
    }
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

pub fn index_dir() -> PathBuf {
    if let Ok(custom) = std::env::var("PICKPICK_PROTECT_INDEX") {
        if !custom.is_empty() {
            return PathBuf::from(custom);
        }
    }
    let base = std::env::var("LOCALAPPDATA").unwrap_or_else(|_| ".".into());
    PathBuf::from(base).join("pickpick").join("protect-index")
}

pub fn planned_protect_dir(root: &DirectoryIdentity, token: &str) -> Result<String, String> {
    let mount = volume_mount(&root.open_path)?;
    Ok(format!("{mount}pickpick-protect\\{token}"))
}

pub fn confirm_notice(root: &DirectoryIdentity, bytes: u64) -> String {
    let place = planned_protect_dir(root, "<操作标识>").unwrap_or_else(|error| error);
    format!(
        "提交前会额外复制约 {bytes} 字节到同卷保护目录（{place}）。应用放回只把暂存原件无覆盖地归位，不消耗回收站里的副本。系统还原只会回到副本工作目录。清空回收站不会删除保护目录中的原件。没有自动到期或后台补删。"
    )
}

pub fn refuse_if_space_short(root_open: &str, needed: u64) -> Result<u64, String> {
    let mount = volume_mount(root_open)?;
    let free = free_bytes(&mount)?;
    if free < needed.saturating_add(1024 * 1024) {
        return Err(format!("同卷可用空间 {free} 字节，不足以再复制 {needed} 字节，原件未动"));
    }
    Ok(free)
}

pub fn run(request: &ProtectRequest, stop: StopAfter) -> ProtectReport {
    run_cancellable(request, stop, None)
}

pub fn run_cancellable(request: &ProtectRequest, stop: StopAfter, cancel: Option<&std::sync::atomic::AtomicBool>) -> ProtectReport {
    match prepare(request) {
        Ok(record) => advance(record, stop, cancel),
        Err(message) => ProtectReport {
            operation_token: request.token.clone(),
            files: request
                .targets
                .iter()
                .map(|target| untouched(target, "stopped", &message))
                .collect(),
            protect_dir: String::new(),
            space_bytes: request.targets.iter().map(|target| target.byte_size).sum(),
            notice: message,
            disk_changed: false,
        },
    }
}

pub fn restore_one(token: &str, relative: &str, stop: StopAfter) -> ProtectFileReport {
    let mut record = match load_journal(token) {
        Ok(record) => record,
        Err(message) => {
            return ProtectFileReport {
                photo_id: String::new(),
                display_name: String::new(),
                relative_name: relative.to_string(),
                original_path: String::new(),
                status: TrashFileStatus::Failed { message: message.clone() },
                stage: "review".to_string(),
                staged_path: String::new(),
                recycle_parsing: String::new(),
                work_dir: String::new(),
                restore_dir: String::new(),
                byte_size: 0,
                sha256: String::new(),
                pre_flags: 0,
                post_hr: 0,
                note: message,
            };
        }
    };
    let Some(index) = record.items.iter().position(|item| item.relative == relative) else {
        return failed_report(relative, "保护目录里没有这份暂存记录");
    };
    if let Err(message) = restore_item(&mut record, index, stop) {
        let item = &record.items[index];
        return report_item(&record, item, TrashFileStatus::NeedsVerification { message: message.clone() }, &message);
    }
    let item = &record.items[index];
    let status = if item.stage == "restored" {
        TrashFileStatus::Moved {
            result_path: Some(item.original_path.clone()),
            target_available: true,
        }
    } else if item.stage == "restore_intent" {
        TrashFileStatus::Unprocessed {
            reason: "已记下归位意图，尚未移动".to_string(),
        }
    } else {
        TrashFileStatus::Failed {
            message: item.note.clone(),
        }
    };
    report_item(&record, item, status, &item.note)
}

pub fn restore_next_staged() -> String {
    let Some(choice) = next_staged_restore() else {
        return "没有可放回的暂存原件。回收站中的副本会保留。".to_string();
    };
    let report = restore_one(&choice.0, &choice.1, StopAfter::RunToEnd);
    format!(
        "{}：{}。这次只归位暂存原件，未续删，也未消耗回收站副本。",
        choice.1, report.note
    )
}

#[derive(Default)]
pub struct Recovery {
    pub candidate: Option<(String, String)>,
    pub original: String,
    pub indexed: bool,
    pub warning: Option<String>,
}

pub fn next_staged_restore() -> Option<(String, String)> {
    recovery().candidate
}

pub fn recovery() -> Recovery {
    let mut summary = Recovery::default();
    let entries = match fs::read_dir(index_dir()) {
        Ok(entries) => entries,
        Err(error) => {
            if error.kind() != std::io::ErrorKind::NotFound {
                summary.warning = Some(format!("无法读取本机恢复记录。{error}"));
            }
            return summary;
        }
    };
    for entry in entries {
        let Ok(entry) = entry else {
            summary.warning = Some("部分恢复记录无法读取。".into());
            continue;
        };
        let path = entry.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("journal") { continue; }
        summary.indexed = true;
        let token = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("");
        let Ok(record) = load_journal(token) else {
            summary.warning = Some("部分恢复记录无法读取，请查看记录。".into());
            continue;
        };
        if let Some(item) = record.items.iter().find(|item| {
            item.stage == "staged"
                || item.stage == "restore_intent"
                || (item.stage == "recycled" && staged_on_disk(&record, item).is_some())
        }) {
            summary.candidate = Some((token.to_string(), item.relative.clone()));
            summary.original = item.original_path.clone();
            break;
        }
    }
    summary
}

pub fn reconcile_lines() -> Vec<String> {
    let mut lines = Vec::new();
    let dir = index_dir();
    let entries = match fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(_) => return lines,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("journal") {
            continue;
        }
        let token = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("").to_string();
        match load_journal(&token) {
            Ok(record) => lines.extend(describe_record(&record)),
            Err(message) => lines.push(format!("{token}：记录损坏或无法读取（{message}），未自动移动")),
        }
    }
    lines
}

pub fn open_recorded_dir(path: &str) -> Result<(), String> {
    if path.is_empty() || path.contains("..") || path.contains(['\n', '\r']) {
        return Err("没有可打开的保护目录".to_string());
    }
    let norm = normalize_path(path);
    if !norm.contains("\\pickpick-protect\\") {
        return Err("拒绝打开保护目录以外的路径".to_string());
    }
    let handle = open_dir_destination(path)?;
    let final_path = final_path(handle.0).map_err(|code| format!("无法读取保护目录最终路径（{code}）"))?;
    if !normalize_path(&final_path).contains("\\pickpick-protect\\") {
        return Err("保护目录最终路径不受控，未打开".to_string());
    }
    drop(handle);
    let wide_path = wide(path);
    let op = wide("explore");
    let code = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            op.as_ptr(),
            wide_path.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            SW_SHOWNORMAL,
        )
    };
    if (code as isize) <= 32 {
        Err(format!("无法打开保护目录（{}）", code as isize))
    } else {
        Ok(())
    }
}

#[derive(Clone, Debug)]
struct Journal {
    token: String,
    library_id: String,
    day_key: String,
    root_volume: u64,
    root_file: u128,
    root_open: String,
    root_display: String,
    work: String,
    restore: String,
    work_volume: u64,
    work_file: u128,
    restore_volume: u64,
    restore_file: u128,
    items: Vec<ItemRec>,
}

#[derive(Clone, Debug)]
struct ItemRec {
    relative: String,
    photo: String,
    display: String,
    stage: String,
    volume: u64,
    file_id: u128,
    size: u64,
    modified: String,
    changed: String,
    content: u64,
    sha: String,
    copy_volume: u64,
    copy_file: u128,
    staged_path: String,
    recycle_parsing: String,
    recycle_pidl: String,
    pre_flags: u32,
    post_hr: i32,
    note: String,
    original_path: String,
}

fn prepare(request: &ProtectRequest) -> Result<Journal, String> {
    if request.token.len() < 16 || request.token.chars().any(|ch| !ch.is_ascii_hexdigit()) {
        return Err("操作标识不可用，未移动原件".to_string());
    }
    if request.targets.is_empty() {
        return Err("没有可移动的文件".to_string());
    }
    let mut names = Vec::new();
    let mut ids = Vec::new();
    let mut bytes = 0u64;
    for target in &request.targets {
        if !crate::trash::is_direct_child(&target.relative_name) {
            return Err(format!("{}：不是根目录的直接子项，整批未移动", target.relative_name));
        }
        if names.iter().any(|name: &String| name == &target.relative_name) || ids.contains(&target.identity) {
            return Err(format!("{}：清单里有重复文件，整批未移动", target.relative_name));
        }
        names.push(target.relative_name.clone());
        ids.push(target.identity);
        bytes = bytes.saturating_add(target.byte_size);
    }
    let root = open_dir_locked(&request.root.open_path)?;
    let root_facts = facts(root.0).map_err(|code| format!("无法读取图库根目录（{code}），原件未动"))?;
    if root_facts.reparse || !root_facts.directory {
        return Err("图库根目录是重解析点或不是文件夹，整批未移动".to_string());
    }
    if root_facts.volume != request.root.volume_serial || root_facts.file_id != request.root.file_id {
        return Err("图库根目录身份已变化，整批未移动".to_string());
    }
    preflight_targets(request, &root_facts)?;
    ensure_volume_supports_recycle(&request.root.open_path, bytes)?;
    let mount = volume_mount(&request.root.open_path)?;
    let protect = format!("{mount}pickpick-protect");
    let base = format!("{protect}\\{}", request.token);
    let work = format!("{base}\\work");
    let restore = format!("{base}\\restore");
    create_private_dir(&protect)?;
    create_fresh_dir(&base)?;
    create_fresh_dir(&work)?;
    create_fresh_dir(&restore)?;
    let work_handle = open_dir_locked(&extended(&work))?;
    let restore_handle = open_dir_locked(&extended(&restore))?;
    let work_facts = facts(work_handle.0).map_err(|code| format!("无法读取工作目录（{code}），原件未动"))?;
    let restore_facts = facts(restore_handle.0).map_err(|code| format!("无法读取恢复目录（{code}），原件未动"))?;
    if work_facts.reparse || restore_facts.reparse || work_facts.volume != root_facts.volume {
        return Err("保护目录不可用或不在同一卷，原件未动".to_string());
    }
    let mut items = Vec::new();
    for target in &request.targets {
        items.push(ItemRec {
            relative: target.relative_name.clone(),
            photo: target.photo_id.clone(),
            display: target.display_name.clone(),
            stage: "new".to_string(),
            volume: target.identity.volume_serial,
            file_id: target.identity.file_id,
            size: target.byte_size,
            modified: instant_text(target.modified),
            changed: instant_text(target.changed),
            content: target.content_version,
            sha: String::new(),
            copy_volume: 0,
            copy_file: 0,
            staged_path: String::new(),
            recycle_parsing: String::new(),
            recycle_pidl: String::new(),
            pre_flags: 0,
            post_hr: 0,
            note: String::new(),
            original_path: target.original_path.clone(),
        });
    }
    Ok(Journal {
        token: request.token.clone(),
        library_id: request.library_id.clone(),
        day_key: request.day_key.clone(),
        root_volume: root_facts.volume,
        root_file: root_facts.file_id,
        root_open: request.root.open_path.clone(),
        root_display: request.root.display_path.clone(),
        work: extended(&work),
        restore: extended(&restore),
        work_volume: work_facts.volume,
        work_file: work_facts.file_id,
        restore_volume: restore_facts.volume,
        restore_file: restore_facts.file_id,
        items,
    })
}

fn preflight_targets(request: &ProtectRequest, root_facts: &Facts) -> Result<(), String> {
    for target in &request.targets {
        let path = child_path(&request.root.open_path, &target.relative_name);
        let handle = open_original(&path).map_err(|error| format!("{}：无法预检（{error}），整批未移动", target.relative_name))?;
        let live = facts(handle.0).map_err(|code| format!("{}：无法预检原件（{code}），整批未移动", target.relative_name))?;
        if live.reparse || !live.regular || live.links != 1 {
            return Err(format!("{}：不是单链接普通文件，整批未移动", target.relative_name));
        }
        if live.volume != target.identity.volume_serial || live.file_id != target.identity.file_id || live.size != target.byte_size {
            return Err(format!("{}：原件身份已变化，整批未移动", target.relative_name));
        }
        if instant_text(live.modified) != instant_text(target.modified) || instant_text(live.changed) != instant_text(target.changed) {
            return Err(format!("{}：原件版本已变化，整批未移动", target.relative_name));
        }
        drop(handle);
        let parent = parent_facts(&path)?;
        if parent.reparse || parent.volume != root_facts.volume || parent.file_id != root_facts.file_id {
            return Err(format!("{}：父目录已不是图库根目录，整批未移动", target.relative_name));
        }
    }
    Ok(())
}

fn advance(mut record: Journal, stop: StopAfter, cancel: Option<&std::sync::atomic::AtomicBool>) -> ProtectReport {
    let held = match hold_operation_dirs(&record) {
        Ok(held) => held,
        Err(message) => return report_without_moving(&record, message),
    };
    let mut notice = String::new();
    let mut stop_rest = false;
    let mut staged = 0u32;
    for index in 0..record.items.len() {
        // Finish the active item and its journal before honoring cancellation.
        if !stop_rest && cancel.is_some_and(|flag| flag.load(std::sync::atomic::Ordering::Acquire)) {
            notice = "已取消后续操作，已完成项保留核对记录".to_string();
            stop_rest = true;
        }
        if stop_rest {
            if record.items[index].stage == "new" {
                record.items[index].stage = "stopped".to_string();
                record.items[index].note = "前一项未完成，后续文件未处理".to_string();
            }
            continue;
        }
        match advance_item(&mut record, index, stop, &held) {
            ItemStep::Continue => {
                if record.items[index].stage == "staged" {
                    staged = staged.saturating_add(1);
                    if let StopAfter::AfterStagedFiles(limit) = stop {
                        if staged >= limit {
                            stop_rest = true;
                        }
                    }
                }
            }
            ItemStep::Paused => {
                stop_rest = true;
            }
            ItemStep::Halt(message) => {
                notice = message;
                stop_rest = true;
            }
        }
    }
    let files = record
        .items
        .iter()
        .map(|item| {
            let status = status_of(item);
            report_item(&record, item, status, &item.note)
        })
        .collect();
    let disk_changed = record.items.iter().any(|item| {
        matches!(
            item.stage.as_str(),
            "copied" | "recycled" | "staged" | "review" | "restore_intent" | "restored"
        )
    });
    ProtectReport {
        operation_token: record.token.clone(),
        files,
        protect_dir: reported_protect_dir(&record),
        space_bytes: record.items.iter().map(|item| item.size).sum(),
        notice,
        disk_changed,
    }
}

enum ItemStep {
    Continue,
    Paused,
    Halt(String),
}

fn advance_item(record: &mut Journal, index: usize, stop: StopAfter, held: &Held) -> ItemStep {
    if matches!(record.items[index].stage.as_str(), "staged" | "restored" | "stopped" | "review") {
        return ItemStep::Continue;
    }
    if record.items[index].stage == "new" {
        record.items[index].stage = "intent".to_string();
        record.items[index].note = "已记录意图，原件仍在原路径".to_string();
        if let Err(message) = save_journal(record) {
            record.items[index].stage = "stopped".to_string();
            record.items[index].note = message.clone();
            return ItemStep::Halt(message);
        }
        if stop == StopAfter::AfterIntent {
            return ItemStep::Paused;
        }
    }
    if record.items[index].stage == "intent" {
        let source = match copy_original(record, index, held) {
            Ok(source) => source,
            Err(message) => return ItemStep::Halt(message),
        };
        if matches!(stop, StopAfter::AfterCopied | StopAfter::BeforeShell) {
            return ItemStep::Paused;
        }
        return finish_from_copied(record, index, source, stop, held);
    }
    if record.items[index].stage == "copied" {
        if stop == StopAfter::BeforeShell {
            return ItemStep::Paused;
        }
        let source = match reopen_original(record, index) {
            Ok(source) => source,
            Err(message) => return ItemStep::Halt(message),
        };
        return finish_from_copied(record, index, source, stop, held);
    }
    if record.items[index].stage == "recycled" {
        if stop == StopAfter::BeforeOriginalRename {
            return ItemStep::Paused;
        }
        let source = match reopen_original(record, index) {
            Ok(source) => source,
            Err(message) => return ItemStep::Halt(message),
        };
        if let Err(message) = stage_original(record, index, source, held) {
            return ItemStep::Halt(message);
        }
    }
    ItemStep::Continue
}

fn finish_from_copied(record: &mut Journal, index: usize, source: Owned, stop: StopAfter, held: &Held) -> ItemStep {
    if let Err(message) = recycle_copy(record, index) {
        return ItemStep::Halt(message);
    }
    if matches!(stop, StopAfter::AfterShell | StopAfter::BeforeOriginalRename) {
        return ItemStep::Paused;
    }
    if record.items[index].stage != "recycled" {
        return ItemStep::Halt(record.items[index].note.clone());
    }
    match stage_original(record, index, source, held) {
        Ok(()) => ItemStep::Continue,
        Err(message) => ItemStep::Halt(message),
    }
}

fn reopen_original(record: &mut Journal, index: usize) -> Result<Owned, String> {
    let item = record.items[index].clone();
    let source = open_original(&child_path(&record.root_open, &item.relative))?;
    let live = facts(source.0).map_err(|code| format!("无法重新核对原件（{code}）"))?;
    let identity_ok = live.volume == item.volume && live.file_id == item.file_id && live.size == item.size && live.links == 1 && !live.reparse;
    let version_ok = instant_text(live.modified) == item.modified && instant_text(live.changed) == item.changed;
    if !identity_ok || !version_ok {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "继续操作时原件身份或版本已变化，未再生成副本，也未跳过回收凭据".to_string();
        let _ = save_journal(record);
        return Err(record.items[index].note.clone());
    }
    if item.stage == "recycled" {
        if let Err(message) = recycle_still_matches(&item) {
            record.items[index].stage = "review".to_string();
            record.items[index].note = message;
            let _ = save_journal(record);
            return Err(record.items[index].note.clone());
        }
    }
    Ok(source)
}

fn copy_original(record: &mut Journal, index: usize, held: &Held) -> Result<Owned, String> {
    let item = record.items[index].clone();
    let source_path = child_path(&record.root_open, &item.relative);
    let copy_path = child_path(&record.work, &item.relative);
    if path_exists(&copy_path) {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "意图阶段已有同名副本，未再生成第二份，也未交给 Shell".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let source = open_original(&source_path)?;
    let live = facts(source.0).map_err(|code| format!("{}：无法读取原件（{code}）", item.relative))?;
    if live.reparse || !live.regular || live.links != 1 {
        record.items[index].stage = "stopped".to_string();
        record.items[index].note = format!("{}：不是单链接普通文件，未复制", item.relative);
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if live.volume != item.volume || live.file_id != item.file_id || live.size != item.size {
        record.items[index].stage = "stopped".to_string();
        record.items[index].note = format!("{}：原件身份已变化，未复制", item.relative);
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if instant_text(live.modified) != item.modified || instant_text(live.changed) != item.changed {
        record.items[index].stage = "stopped".to_string();
        record.items[index].note = format!("{}：原件时间已变化，未复制", item.relative);
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let parent = parent_facts(&source_path)?;
    let work_now = facts(held.work.0).map_err(|code| format!("无法复核工作目录（{code}）"))?;
    if work_now.reparse || !work_now.directory || work_now.volume != record.work_volume || work_now.file_id != record.work_file {
        record.items[index].stage = "stopped".to_string();
        record.items[index].note = format!("{}：工作目录锁已变化，未复制", item.relative);
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let root_now = facts(held.root.0).map_err(|code| format!("无法复核图库根目录（{code}）"))?;
    if parent.reparse
        || root_now.reparse
        || parent.volume != record.root_volume
        || parent.file_id != record.root_file
        || root_now.volume != record.root_volume
        || root_now.file_id != record.root_file
    {
        record.items[index].stage = "stopped".to_string();
        record.items[index].note = format!("{}：父目录已不是图库根目录，未复制", item.relative);
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let dest = create_exclusive(&copy_path)?;
    let copy_result = (|| {
        write_copy(source.0, dest.0, item.size)?;
        flush_handle(dest.0)?;
        if !bytes_equal(source.0, dest.0)? {
            return Err("副本与原件逐字节不一致，已保留原件".to_string());
        }
        let digest = hash_handle(dest.0)?;
        let copied = facts(dest.0).map_err(|code| format!("无法读取副本身份（{code}）"))?;
        let copy_parent = parent_facts(&copy_path)?;
        if copied.reparse || !copied.regular || copied.links != 1 || copied.volume != record.work_volume {
            return Err("副本不是同卷单链接普通文件".to_string());
        }
        if copy_parent.file_id != record.work_file || copy_parent.volume != record.work_volume {
            return Err("副本父目录与工作目录不一致".to_string());
        }
        Ok((digest, copied.volume, copied.file_id))
    })();
    match copy_result {
        Ok((digest, volume, file_id)) => {
            record.items[index].sha = hex_bytes(&digest);
            record.items[index].copy_volume = volume;
            record.items[index].copy_file = file_id;
            record.items[index].stage = "copied".to_string();
            record.items[index].note = "副本已逐字节复核，原件仍锁定在原路径".to_string();
            save_journal(record)?;
            Ok(source)
        }
        Err(message) => {
            let left = final_path(dest.0).unwrap_or_else(|_| copy_path.clone());
            drop(dest);
            record.items[index].stage = "review".to_string();
            record.items[index].note = format!(
                "{}：{message}。不完整副本留在 {left}，未做永久清理，原件仍在原路径",
                item.relative
            );
            save_journal(record)?;
            Err(record.items[index].note.clone())
        }
    }
}

fn recycle_copy(record: &mut Journal, index: usize) -> Result<(), String> {
    let item = record.items[index].clone();
    let copy_path = child_path(&record.work, &item.relative);
    let handle = open_copy_shared(&copy_path)?;
    let live = facts(handle.0).map_err(|code| format!("无法复核副本（{code}）"))?;
    if live.volume != item.copy_volume || live.file_id != item.copy_file || live.size != item.size || live.links != 1 || live.reparse
    {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "副本在交给 Shell 前已变化，原件留在原路径".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let digest = hash_handle(handle.0)?;
    if hex_bytes(&digest) != item.sha {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "副本内容与记录不一致，未交给 Shell".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let final_path = final_path(handle.0).map_err(|code| format!("无法取得副本最终路径（{code}）"))?;
    let expected = CopyExpectation {
        final_path,
        volume_serial: live.volume,
        file_id: live.file_id,
        byte_size: live.size,
        sha256: digest,
        parent_volume: record.work_volume,
        parent_file_id: record.work_file,
    };
    drop(handle);
    match shell_recycle_verified_copy(expected) {
        ShellCopyOutcome::Verified(proof) => {
            record.items[index].recycle_parsing = proof.parsing_name;
            record.items[index].recycle_pidl = hex_bytes(&proof.pidl);
            record.items[index].pre_flags = proof.pre_flags;
            record.items[index].post_hr = proof.post_hr;
            record.items[index].stage = "recycled".to_string();
            record.items[index].note = format!(
                "副本已核实进入回收站，Pre 标志 {:#x}，Post {:#x}。原件尚未离开原路径",
                proof.pre_flags, proof.post_hr
            );
            save_journal(record)?;
            Ok(())
        }
        ShellCopyOutcome::Untouched(message) => {
            record.items[index].stage = "copied".to_string();
            record.items[index].note = format!("Shell 未取走副本，原件未动：{message}");
            save_journal(record)?;
            Err(record.items[index].note.clone())
        }
        ShellCopyOutcome::Unverified(message) => {
            record.items[index].stage = "review".to_string();
            record.items[index].note = format!("副本去向未能核实，原件留在原路径：{message}");
            save_journal(record)?;
            Err(record.items[index].note.clone())
        }
    }
}

fn stage_original(record: &mut Journal, index: usize, source: Owned, held: &Held) -> Result<(), String> {
    let item = record.items[index].clone();
    let source_path = child_path(&record.root_open, &item.relative);
    let live = facts(source.0).map_err(|code| format!("无法在提交前读取原件（{code}）"))?;
    if live.volume != item.volume || live.file_id != item.file_id || live.size != item.size || live.links != 1 || live.reparse {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "副本已回收，但原件身份已变化，未再移动原件，也未生成新副本".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if instant_text(live.modified) != item.modified || instant_text(live.changed) != item.changed {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "副本已回收，但原件版本已变化，未再移动原件".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if let Err(message) = recycle_still_matches(&item) {
        record.items[index].stage = "review".to_string();
        record.items[index].note = message;
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let restore_facts = facts(held.restore.0).map_err(|code| format!("无法读取保护目录（{code}）"))?;
    if restore_facts.volume != record.restore_volume || restore_facts.file_id != record.restore_file || restore_facts.reparse || !restore_facts.directory {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "副本已回收，保护目录身份已变化，原件留在原路径".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if let Err(code) = rename_into(source.0, held.restore.0, &item.relative) {
        record.items[index].stage = "review".to_string();
        record.items[index].note = format!(
            "副本已回收，原件仍应在 {}，提交到保护目录失败（{code}）。请勿重试生成新副本",
            item.original_path
        );
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let staged_final = final_path(source.0).map_err(|code| format!("原件提交后无法读取最终路径（{code}）"))?;
    let staged_path = dos_path(&staged_final);
    let staged_facts = facts(source.0).map_err(|code| format!("无法复核暂存原件（{code}）"))?;
    let staged_parent = parent_facts(&staged_path)?;
    if staged_parent.reparse || staged_parent.volume != record.restore_volume || staged_parent.file_id != record.restore_file {
        record.items[index].stage = "review".to_string();
        record.items[index].staged_path = staged_path;
        record.items[index].note = "提交后的父目录不是已锁定的保护目录，需要人工核对".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if staged_facts.volume != item.volume || staged_facts.file_id != item.file_id || staged_facts.size != item.size {
        record.items[index].stage = "review".to_string();
        record.items[index].staged_path = staged_path;
        record.items[index].note = "保护目录中的文件身份与原件不一致，需要人工核对".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    if path_exists(&source_path) {
        record.items[index].stage = "review".to_string();
        record.items[index].staged_path = staged_path;
        record.items[index].note = "原路径出现了新文件，已保留该文件且未覆盖。暂存原件在保护目录".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    record.items[index].stage = "staged".to_string();
    record.items[index].staged_path = staged_path;
    record.items[index].note = "原件已进入保护目录。系统回收站里的是副本，应用放回不消耗它".to_string();
    save_journal(record)?;
    Ok(())
}

fn restore_item(record: &mut Journal, index: usize, stop: StopAfter) -> Result<(), String> {
    if record.items[index].stage == "restored" {
        return Ok(());
    }
    if record.items[index].stage == "recycled" {
        let item = record.items[index].clone();
        let Some(path) = staged_on_disk(record, &item) else {
            return Err("日志仍是回收后，保护目录没有核对到同一原件，未自动移动".to_string());
        };
        record.items[index].stage = "staged".to_string();
        record.items[index].staged_path = path;
        record.items[index].note = "显式对账：原件已在保护目录，日志此前停在回收后。未续删。".to_string();
        save_journal(record)?;
    }
    let item = record.items[index].clone();
    if item.stage != "staged" && item.stage != "restore_intent" {
        return Err(format!("{}：这份记录还不能放回（{}）", item.relative, item.stage));
    }
    let root = open_dir_destination(&record.root_open)?;
    let root_facts = facts(root.0).map_err(|code| format!("无法读取图库根目录（{code}）"))?;
    if root_facts.volume != record.root_volume || root_facts.file_id != record.root_file || root_facts.reparse || !root_facts.directory {
        return Err("图库根目录身份已变化或已被替换，未放回".to_string());
    }
    let root_final = final_path(root.0).map_err(|code| format!("无法读取图库根最终路径（{code}）"))?;
    if root_final.is_empty() {
        return Err("图库根目录最终路径为空，未放回".to_string());
    }
    let destination_check = child_path(&record.root_open, &item.relative);
    if path_exists(&destination_check) {
        if same_original(&destination_check, &item)? {
            record.items[index].stage = "restored".to_string();
            record.items[index].note = "原路径已是同一原件，对账为已归位，未再移动".to_string();
            save_journal(record)?;
            return Ok(());
        }
        return Err(format!("{}：原位置已有其他文件，未覆盖，暂存原件仍可重试", item.relative));
    }
    let staged_path = controlled_child(&record.restore, &record.token, &item.relative)?;
    if !item.staged_path.is_empty() && !same_controlled_path(&item.staged_path, &staged_path) {
        return Err("索引里的暂存路径不受控，未放回".to_string());
    }
    let restore = open_dir_destination(&record.restore)?;
    let restore_facts = facts(restore.0).map_err(|code| format!("无法读取保护目录（{code}）"))?;
    if restore_facts.reparse || !restore_facts.directory || restore_facts.volume != record.restore_volume || restore_facts.file_id != record.restore_file {
        return Err("保护目录身份已变化或是重解析点，未放回".to_string());
    }
    let staged = open_original(&staged_path)?;
    let live = facts(staged.0).map_err(|code| format!("无法读取暂存原件（{code}）"))?;
    if live.volume != item.volume || live.file_id != item.file_id || live.size != item.size || live.links != 1 || live.reparse {
        return Err("暂存原件身份已变化，未放回".to_string());
    }
    let digest = hash_handle(staged.0)?;
    if item.sha.is_empty() || hex_bytes(&digest) != item.sha {
        return Err("暂存原件内容与记录不一致，未放回".to_string());
    }
    let parent = parent_facts(&staged_path)?;
    if parent.volume != record.restore_volume || parent.file_id != record.restore_file {
        return Err("保护目录身份与记录不一致，未放回".to_string());
    }
    record.items[index].stage = "restore_intent".to_string();
    record.items[index].note = "已记录归位意图，尚未移动".to_string();
    save_journal(record)?;
    if stop == StopAfter::BeforeRestore {
        return Ok(());
    }
    if let Err(code) = rename_into(staged.0, root.0, &item.relative) {
        record.items[index].note = format!("归位失败（{code}），暂存原件仍保留，可重试");
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    let destination = dos_path(&final_path(staged.0).map_err(|code| format!("归位后无法读取最终路径（{code}）"))?);
    let back_parent = parent_facts(&destination)?;
    if back_parent.reparse || back_parent.volume != record.root_volume || back_parent.file_id != record.root_file {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "归位后的父目录不是原来的图库根目录，已停止".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    drop(staged);
    drop(root);
    drop(restore);
    if !same_original(&destination, &item)? {
        record.items[index].stage = "review".to_string();
        record.items[index].note = "归位后的文件身份与原件不一致，已停止".to_string();
        save_journal(record)?;
        return Err(record.items[index].note.clone());
    }
    record.items[index].stage = "restored".to_string();
    record.items[index].note = "已按原件身份归位，未覆盖其他文件".to_string();
    save_journal(record)?;
    if stop == StopAfter::AfterRestore {
        return Ok(());
    }
    Ok(())
}

fn same_original(path: &str, item: &ItemRec) -> Result<bool, String> {
    let handle = match open_original(path) {
        Ok(handle) => handle,
        Err(_) => return Ok(false),
    };
    let live = facts(handle.0).map_err(|code| format!("无法核对归位文件（{code}）"))?;
    if live.volume != item.volume || live.file_id != item.file_id || live.size != item.size || live.links != 1 || live.reparse {
        return Ok(false);
    }
    let digest = hash_handle(handle.0)?;
    Ok(hex_bytes(&digest) == item.sha)
}

fn ensure_volume_supports_recycle(root_open: &str, needed: u64) -> Result<(), String> {
    let mount = volume_mount(root_open)?;
    let wide_mount = wide(&mount);
    let kind = unsafe { GetDriveTypeW(wide_mount.as_ptr()) };
    if kind != DRIVE_FIXED {
        return Err("只在可核实的本地固定卷上回收，当前卷不受支持，原件未动".to_string());
    }
    let mut flags = 0u32;
    let ok = unsafe {
        GetVolumeInformationW(
            wide_mount.as_ptr(),
            std::ptr::null_mut(),
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut flags,
            std::ptr::null_mut(),
            0,
        )
    };
    if ok == 0 {
        return Err(format!("无法核实卷能力（{}），原件未动", unsafe { GetLastError() }));
    }
    if flags & FILE_READ_ONLY_VOLUME != 0 {
        return Err("卷是只读的，原件未动".to_string());
    }
    if policy_dword(HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer", "NoRecycleFiles") == Some(1)
        || policy_dword(HKEY_LOCAL_MACHINE, r"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer", "NoRecycleFiles") == Some(1)
        || policy_dword(HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket", "NukeOnDelete") == Some(1)
    {
        return Err("系统策略会永久删除，已拒绝执行，原件未动".to_string());
    }
    let guid = volume_guid_from_mount(&mount)?;
    let volume_key = format!(r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\{guid}");
    if policy_dword(HKEY_CURRENT_USER, &volume_key, "NukeOnDelete") == Some(1) {
        return Err("此卷的回收策略会永久删除，已拒绝执行，原件未动".to_string());
    }
    let mut info = SHQUERYRBINFO {
        cbSize: std::mem::size_of::<SHQUERYRBINFO>() as u32,
        i64Size: 0,
        i64NumItems: 0,
    };
    let hr = unsafe { SHQueryRecycleBinW(wide_mount.as_ptr(), &mut info) };
    if hr < 0 {
        return Err(format!("无法核实回收站（{hr:#x}），原件未动"));
    }
    if let Some(max_mb) = policy_dword(HKEY_CURRENT_USER, &volume_key, "MaxCapacity") {
        if max_mb == 0 || (info.i64Size as u64).saturating_add(needed) > u64::from(max_mb).saturating_mul(1024 * 1024) {
            return Err("回收站容量不足或已关闭，已拒绝执行，原件未动".to_string());
        }
    }
    refuse_if_space_short(root_open, needed)?;
    Ok(())
}

fn policy_dword(hive: HKEY, subkey: &str, value: &str) -> Option<u32> {
    let mut data = 0u32;
    let mut size = 4u32;
    let mut kind = 0u32;
    let subkey = wide(subkey);
    let value = wide(value);
    let code = unsafe {
        RegGetValueW(
            hive,
            subkey.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_DWORD,
            &mut kind,
            &mut data as *mut u32 as *mut _,
            &mut size,
        )
    };
    if code == 0 { Some(data) } else { None }
}

fn volume_guid_root(final_path: &str) -> Result<String, String> {
    let start = final_path.find("Volume{").ok_or_else(|| "卷 GUID 不可读".to_string())?;
    let end = final_path[start..].find('}').ok_or_else(|| "卷 GUID 不可读".to_string())?;
    Ok(format!("\\\\?\\{}\\", &final_path[start..start + end + 1]))
}

fn volume_mount(open_path: &str) -> Result<String, String> {
    let handle = open_dir_shared(open_path)?;
    let guid = final_path_flags(handle.0, 1).map_err(|code| format!("无法读取卷路径（{code}）"))?;
    let volume = volume_guid_root(&guid)?;
    let mut buffer = vec![0u16; 1024];
    let mut needed = 0u32;
    let ok = unsafe {
        GetVolumePathNamesForVolumeNameW(wide(&volume).as_ptr(), buffer.as_mut_ptr(), buffer.len() as u32, &mut needed)
    };
    if ok == 0 {
        return Err(format!("无法取得卷挂载点（{}）", unsafe { GetLastError() }));
    }
    let text = wide_slice(&buffer);
    let mount = text.split('\u{0}').find(|item| !item.is_empty()).unwrap_or("");
    if mount.is_empty() {
        return Err("卷没有挂载点".to_string());
    }
    let mut mount = mount.to_string();
    if !mount.ends_with('\\') {
        mount.push('\\');
    }
    Ok(mount)
}

fn volume_guid_from_mount(mount: &str) -> Result<String, String> {
    let root = mount.trim_end_matches('\\');
    let root = if root.ends_with(':') { format!("{root}\\") } else { root.to_string() };
    let handle = open_dir_shared(&extended(&root))?;
    let guid = final_path_flags(handle.0, 1).map_err(|code| format!("无法读取卷 GUID（{code}）"))?;
    let start = guid.find('{').ok_or_else(|| "卷 GUID 不可读".to_string())?;
    let end = guid.find('}').ok_or_else(|| "卷 GUID 不可读".to_string())?;
    Ok(guid[start..=end].to_string())
}

fn free_bytes(mount: &str) -> Result<u64, String> {
    let mut free = 0u64;
    let ok = unsafe { GetDiskFreeSpaceExW(wide(mount).as_ptr(), &mut free, std::ptr::null_mut(), std::ptr::null_mut()) };
    if ok == 0 {
        Err(format!("无法读取可用空间（{}）", unsafe { GetLastError() }))
    } else {
        Ok(free)
    }
}

struct Owned(HANDLE);

impl Drop for Owned {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe { CloseHandle(self.0) };
        }
    }
}

struct Facts {
    volume: u64,
    file_id: u128,
    size: u64,
    links: u32,
    reparse: bool,
    regular: bool,
    directory: bool,
    modified: Option<FileInstant>,
    changed: Option<FileInstant>,
}

fn facts(handle: HANDLE) -> Result<Facts, u32> {
    let basic = info::<FILE_BASIC_INFO>(handle, FileBasicInfo)?;
    let standard = info::<FILE_STANDARD_INFO>(handle, FileStandardInfo)?;
    let id = info::<FILE_ID_INFO>(handle, FileIdInfo)?;
    Ok(Facts {
        volume: id.VolumeSerialNumber,
        file_id: u128::from_le_bytes(id.FileId.Identifier),
        size: u64::try_from(standard.EndOfFile).unwrap_or(0),
        links: standard.NumberOfLinks,
        reparse: basic.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0,
        regular: standard.Directory == 0,
        directory: standard.Directory != 0,
        modified: filetime_to_instant(basic.LastWriteTime),
        changed: filetime_to_instant(basic.ChangeTime),
    })
}

fn info<T>(handle: HANDLE, class: i32) -> Result<T, u32> {
    let mut value = unsafe { std::mem::zeroed() };
    let ok = unsafe { GetFileInformationByHandleEx(handle, class, &mut value as *mut T as *mut _, std::mem::size_of::<T>() as u32) };
    if ok == 0 { Err(unsafe { GetLastError() }) } else { Ok(value) }
}

struct Held {
    root: Owned,
    work: Owned,
    restore: Owned,
}

fn hold_operation_dirs(record: &Journal) -> Result<Held, String> {
    let root = open_dir_destination(&record.root_open)?;
    let root_facts = facts(root.0).map_err(|code| format!("无法锁定图库根目录（{code}）"))?;
    if root_facts.volume != record.root_volume || root_facts.file_id != record.root_file {
        return Err("图库根目录身份已变化，未移动".to_string());
    }
    let work = open_dir_destination(&record.work)?;
    let work_facts = facts(work.0).map_err(|code| format!("无法锁定工作目录（{code}）"))?;
    if work_facts.volume != record.work_volume || work_facts.file_id != record.work_file || work_facts.volume != root_facts.volume {
        return Err("工作目录身份已变化，未移动".to_string());
    }
    let work_final = final_path(work.0).map_err(|code| format!("无法读取工作目录最终路径（{code}）"))?;
    controlled_dir(&work_final, &record.token, "work")?;
    let restore = open_dir_destination(&record.restore)?;
    let restore_facts = facts(restore.0).map_err(|code| format!("无法锁定保护目录（{code}）"))?;
    if restore_facts.volume != record.restore_volume || restore_facts.file_id != record.restore_file || restore_facts.volume != root_facts.volume {
        return Err("保护目录身份已变化，未移动".to_string());
    }
    let restore_final = final_path(restore.0).map_err(|code| format!("无法读取保护目录最终路径（{code}）"))?;
    controlled_dir(&restore_final, &record.token, "restore")?;
    Ok(Held { root, work, restore })
}

fn report_without_moving(record: &Journal, notice: String) -> ProtectReport {
    let files = record.items.iter().map(|item| report_item(record, item, status_of(item), &item.note)).collect();
    ProtectReport {
        operation_token: record.token.clone(),
        files,
        protect_dir: String::new(),
        space_bytes: record.items.iter().map(|item| item.size).sum(),
        notice,
        disk_changed: false,
    }
}

fn open_dir_locked(path: &str) -> Result<Owned, String> {
    open_dir(path, FILE_SHARE_READ | FILE_SHARE_WRITE)
}

fn open_dir_shared(path: &str) -> Result<Owned, String> {
    open_dir(path, FILE_SHARE_READ | FILE_SHARE_WRITE | windows_sys::Win32::Storage::FileSystem::FILE_SHARE_DELETE)
}

fn open_dir_destination(path: &str) -> Result<Owned, String> {
    let handle = unsafe {
        CreateFileW(
            wide(path).as_ptr(),
            FILE_GENERIC_READ | FILE_GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(format!("无法打开目标目录 {path}（{}）", unsafe { GetLastError() }));
    }
    let owned = Owned(handle);
    let live = facts(owned.0).map_err(|code| format!("无法核对目标目录 {path}（{code}）"))?;
    if live.reparse || !live.directory {
        return Err(format!("{path} 是重解析点或不是文件夹"));
    }
    Ok(owned)
}

fn open_dir(path: &str, share: u32) -> Result<Owned, String> {
    let handle = unsafe {
        CreateFileW(
            wide(path).as_ptr(),
            FILE_GENERIC_READ | 0x0020,
            share,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        Err(format!("无法打开目录 {path}（{}）", unsafe { GetLastError() }))
    } else {
        Ok(Owned(handle))
    }
}

fn open_original(path: &str) -> Result<Owned, String> {
    let handle = unsafe {
        CreateFileW(
            wide(path).as_ptr(),
            FILE_GENERIC_READ | DELETE,
            FILE_SHARE_READ,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        let code = unsafe { GetLastError() };
        if code == ERROR_SHARING_VIOLATION {
            return Err("原件正被其他程序占用，未解锁后重试".to_string());
        }
        if code == ERROR_FILE_NOT_FOUND {
            return Err("原件不在预期路径".to_string());
        }
        return Err(format!("无法打开原件（{code}）"));
    }
    Ok(Owned(handle))
}

fn open_copy_shared(path: &str) -> Result<Owned, String> {
    let handle = unsafe {
        CreateFileW(
            wide(path).as_ptr(),
            FILE_GENERIC_READ,
            FILE_SHARE_READ | windows_sys::Win32::Storage::FileSystem::FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        Err(format!("无法打开副本（{}）", unsafe { GetLastError() }))
    } else {
        Ok(Owned(handle))
    }
}

fn create_exclusive(path: &str) -> Result<Owned, String> {
    let handle = unsafe {
        CreateFileW(
            wide(path).as_ptr(),
            FILE_GENERIC_READ | FILE_GENERIC_WRITE,
            0,
            std::ptr::null(),
            CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        let code = unsafe { GetLastError() };
        if code == ERROR_ALREADY_EXISTS {
            return Err("副本目标已存在，未覆盖".to_string());
        }
        return Err(format!("无法创建副本（{code}）"));
    }
    Ok(Owned(handle))
}

fn create_fresh_dir(path: &str) -> Result<(), String> {
    let extended_path = extended(path);
    let descriptor = user_security()?;
    let attributes = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor,
        bInheritHandle: 0,
    };
    let ok = unsafe { CreateDirectoryW(wide(&extended_path).as_ptr(), &attributes) };
    let code = if ok == 0 { unsafe { GetLastError() } } else { 0 };
    unsafe { LocalFree(descriptor as _) };
    if ok == 0 {
        if code == ERROR_ALREADY_EXISTS {
            return Err(format!("{path} 已存在，拒绝覆盖"));
        }
        return Err(format!("无法创建保护目录（{code}）"));
    }
    verify_created_dir(&extended_path, path)
}

fn create_private_dir(path: &str) -> Result<(), String> {
    let extended_path = extended(path);
    if path_exists(&extended_path) || path_exists(path) {
        let handle = open_dir_destination(&extended_path).or_else(|_| open_dir_destination(path))?;
        let live = facts(handle.0).map_err(|code| format!("无法核对已有保护目录（{code}），未改写权限"))?;
        if live.reparse || !live.directory {
            return Err(format!("{path} 是重解析点或不是目录，未改写已有权限"));
        }
        return verify_user_only_dacl(handle.0, path);
    }
    create_fresh_dir(path)
}

fn verify_created_dir(extended_path: &str, path: &str) -> Result<(), String> {
    let handle = open_dir_destination(extended_path)?;
    let live = facts(handle.0).map_err(|code| format!("无法复核新建目录（{code}）"))?;
    if live.reparse || !live.directory {
        return Err(format!("{path} 创建后不是普通目录"));
    }
    verify_user_only_dacl(handle.0, path)
}

fn verify_user_only_dacl(handle: HANDLE, path: &str) -> Result<(), String> {
    let user = current_user_sid()?;
    let mut dacl = std::ptr::null_mut();
    let mut descriptor = std::ptr::null_mut();
    let code = unsafe {
        GetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut dacl,
            std::ptr::null_mut(),
            &mut descriptor,
        )
    };
    if code != 0 || descriptor.is_null() || dacl.is_null() {
        if !descriptor.is_null() {
            unsafe { LocalFree(descriptor as _) };
        }
        return Err(format!("{path} 没有可核对的访问控制表（{code}），未沿用父目录权限"));
    }
    let mut control = 0u16;
    let mut revision = 0u32;
    let control_ok = unsafe { GetSecurityDescriptorControl(descriptor, &mut control, &mut revision) };
    if control_ok == 0 || control & SE_DACL_PROTECTED == 0 {
        unsafe { LocalFree(descriptor as _) };
        return Err(format!("{path} 仍继承父目录权限，未使用"));
    }
    let mut size = ACL_SIZE_INFORMATION { AceCount: 0, AclBytesInUse: 0, AclBytesFree: 0 };
    let info_ok = unsafe {
        GetAclInformation(
            dacl,
            &mut size as *mut ACL_SIZE_INFORMATION as *mut c_void,
            std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        )
    };
    if info_ok == 0 || size.AceCount == 0 {
        unsafe { LocalFree(descriptor as _) };
        return Err(format!("{path} 的访问控制表不可用，未使用"));
    }
    for index in 0..size.AceCount {
        let mut ace = std::ptr::null_mut();
        if unsafe { GetAce(dacl, index, &mut ace) } == 0 || ace.is_null() {
            unsafe { LocalFree(descriptor as _) };
            return Err(format!("{path} 的访问项不可读，未使用"));
        }
        let header = unsafe { &*(ace as *const ACE_HEADER) };
        if header.AceType != 0 {
            continue;
        }
        let sid = unsafe { ace.add(8) };
        if unsafe { EqualSid(sid, user.sid) } == 0 {
            unsafe { LocalFree(descriptor as _) };
            return Err(format!("{path} 允许了其他身份，未沿用已有目录权限"));
        }
    }
    unsafe { LocalFree(descriptor as _) };
    Ok(())
}

struct UserSid {
    _buffer: Vec<u8>,
    sid: *mut c_void,
}

fn current_user_sid() -> Result<UserSid, String> {
    unsafe {
        let mut token = std::ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(format!("无法读取当前用户（{}）", GetLastError()));
        }
        let mut size = 0u32;
        let _ = GetTokenInformation(token, TokenUser, std::ptr::null_mut(), 0, &mut size);
        if size == 0 {
            CloseHandle(token);
            return Err(format!("无法读取当前用户令牌（{}）", GetLastError()));
        }
        let mut buffer = vec![0u8; size as usize];
        if GetTokenInformation(token, TokenUser, buffer.as_mut_ptr() as *mut _, size, &mut size) == 0 {
            CloseHandle(token);
            return Err(format!("无法读取当前用户身份（{}）", GetLastError()));
        }
        CloseHandle(token);
        let user = &*(buffer.as_ptr() as *const TOKEN_USER);
        let sid = user.User.Sid;
        if sid.is_null() {
            return Err("当前用户身份不可用".to_string());
        }
        Ok(UserSid { _buffer: buffer, sid })
    }
}

fn user_security() -> Result<*mut c_void, String> {
    let mut descriptor = std::ptr::null_mut();
    let sddl = wide(&current_user_sddl()?);
    let ok = unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut descriptor, std::ptr::null_mut()) };
    if ok == 0 || descriptor.is_null() {
        Err(format!("无法限制保护目录的访问权限（{}）", unsafe { GetLastError() }))
    } else {
        Ok(descriptor)
    }
}

fn current_user_sddl() -> Result<String, String> {
    unsafe {
        let mut token = std::ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(format!("无法读取当前用户（{}）", GetLastError()));
        }
        let mut size = 0u32;
        let _ = GetTokenInformation(token, TokenUser, std::ptr::null_mut(), 0, &mut size);
        if size == 0 {
            CloseHandle(token);
            return Err(format!("无法读取当前用户令牌（{}）", GetLastError()));
        }
        let mut buffer = vec![0u8; size as usize];
        if GetTokenInformation(token, TokenUser, buffer.as_mut_ptr() as *mut _, size, &mut size) == 0 {
            CloseHandle(token);
            return Err(format!("无法读取当前用户身份（{}）", GetLastError()));
        }
        let user = &*(buffer.as_ptr() as *const TOKEN_USER);
        let mut text = std::ptr::null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut text) == 0 || text.is_null() {
            CloseHandle(token);
            return Err(format!("无法表示当前用户（{}）", GetLastError()));
        }
        let mut length = 0usize;
        while *text.add(length) != 0 {
            length += 1;
        }
        let sid = String::from_utf16_lossy(std::slice::from_raw_parts(text, length));
        LocalFree(text as _);
        CloseHandle(token);
        if !sid.starts_with("S-") {
            return Err("当前用户身份不可用".to_string());
        }
        Ok(format!("D:P(A;;FA;;;{sid})"))
    }
}

fn write_copy(source: HANDLE, dest: HANDLE, expected: u64) -> Result<(), String> {
    rewind(source)?;
    let mut left = expected;
    let mut buffer = vec![0u8; 1024 * 1024];
    while left > 0 {
        let want = std::cmp::min(left, buffer.len() as u64) as u32;
        let mut read = 0u32;
        let ok = unsafe { ReadFile(source, buffer.as_mut_ptr(), want, &mut read, std::ptr::null_mut()) };
        if ok == 0 {
            return Err(format!("读取原件失败（{}）", unsafe { GetLastError() }));
        }
        if read == 0 {
            return Err("原件读取提前结束".to_string());
        }
        let mut wrote = 0u32;
        let ok = unsafe { WriteFile(dest, buffer.as_ptr(), read, &mut wrote, std::ptr::null_mut()) };
        if ok == 0 || wrote != read {
            return Err(format!("写入副本失败（{}）", unsafe { GetLastError() }));
        }
        left -= u64::from(read);
    }
    let mut extra = [0u8; 1];
    let mut read = 0u32;
    let ok = unsafe { ReadFile(source, extra.as_mut_ptr(), 1, &mut read, std::ptr::null_mut()) };
    if ok == 0 {
        let code = unsafe { GetLastError() };
        if code != 38 && code != 0 {
            return Err(format!("无法确认原件长度（{code}）"));
        }
    } else if read != 0 {
        return Err("原件长度与记录不一致".to_string());
    }
    Ok(())
}

fn bytes_equal(left: HANDLE, right: HANDLE) -> Result<bool, String> {
    rewind(left)?;
    rewind(right)?;
    let mut a = vec![0u8; 1024 * 1024];
    let mut b = vec![0u8; 1024 * 1024];
    loop {
        let mut read_a = 0u32;
        let mut read_b = 0u32;
        let ok_a = unsafe { ReadFile(left, a.as_mut_ptr(), a.len() as u32, &mut read_a, std::ptr::null_mut()) };
        let ok_b = unsafe { ReadFile(right, b.as_mut_ptr(), b.len() as u32, &mut read_b, std::ptr::null_mut()) };
        if ok_a == 0 || ok_b == 0 {
            return Err(format!("逐字节复核失败（{}）", unsafe { GetLastError() }));
        }
        if read_a != read_b || a[..read_a as usize] != b[..read_b as usize] {
            return Ok(false);
        }
        if read_a == 0 {
            return Ok(true);
        }
    }
}

fn hash_handle(handle: HANDLE) -> Result<[u8; 32], String> {
    rewind(handle)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1024 * 1024];
    loop {
        let mut read = 0u32;
        let ok = unsafe { ReadFile(handle, buffer.as_mut_ptr(), buffer.len() as u32, &mut read, std::ptr::null_mut()) };
        if ok == 0 {
            return Err(format!("无法计算内容校验（{}）", unsafe { GetLastError() }));
        }
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read as usize]);
    }
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    Ok(out)
}

fn rewind(handle: HANDLE) -> Result<(), String> {
    let ok = unsafe { SetFilePointerEx(handle, 0, std::ptr::null_mut(), FILE_BEGIN) };
    if ok == 0 {
        Err(format!("无法回到文件开头（{}）", unsafe { GetLastError() }))
    } else {
        Ok(())
    }
}

fn flush_handle(handle: HANDLE) -> Result<(), String> {
    let ok = unsafe { FlushFileBuffers(handle) };
    if ok == 0 { Err(format!("无法刷盘（{}）", unsafe { GetLastError() })) } else { Ok(()) }
}

fn dos_path(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{rest}")
    } else if let Some(rest) = path.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        path.to_string()
    }
}

/// 目录锁在重命名期间保持打开。相对 `RootDirectory` 在本机会返回 87，
/// 这时仍用该句柄的最终路径，禁止覆盖，且不先关闭锁。
fn rename_into(file: HANDLE, directory: HANDLE, leaf: &str) -> Result<(), u32> {
    if !crate::trash::is_direct_child(leaf) {
        return Err(ERROR_INVALID_NAME);
    }
    if rename_with(file, directory, leaf, FileRenameInfoEx).is_ok() {
        return Ok(());
    }
    if rename_with(file, directory, leaf, FileRenameInfo).is_ok() {
        return Ok(());
    }
    let dir = final_path(directory)?;
    let destination = dos_path(&child_path(&dir, leaf));
    rename_with(file, std::ptr::null_mut(), &destination, FileRenameInfo)
}

fn rename_with(file: HANDLE, directory: HANDLE, name: &str, class: i32) -> Result<(), u32> {
    let wide_name: Vec<u16> = std::ffi::OsStr::new(name).encode_wide().chain(std::iter::once(0)).collect();
    let name_bytes = (wide_name.len() - 1) * 2;
    let total = std::mem::size_of::<FILE_RENAME_INFO>() + name_bytes + 2;
    let mut buffer = vec![0u64; total.div_ceil(8)];
    unsafe {
        let info = buffer.as_mut_ptr() as *mut FILE_RENAME_INFO;
        if class == FileRenameInfoEx {
            (*info).Anonymous.Flags = 0;
        } else {
            (*info).Anonymous.ReplaceIfExists = 0;
        }
        (*info).RootDirectory = directory;
        (*info).FileNameLength = name_bytes as u32;
        std::ptr::copy_nonoverlapping(wide_name.as_ptr(), (*info).FileName.as_mut_ptr(), wide_name.len());
        let used = (std::mem::size_of::<FILE_RENAME_INFO>() + name_bytes) as u32;
        let ok = SetFileInformationByHandle(file, class, info as *const _, used);
        if ok == 0 { Err(GetLastError()) } else { Ok(()) }
    }
}

fn parent_facts(path: &str) -> Result<Facts, String> {
    let parent = Path::new(path).parent().and_then(|path| path.to_str()).ok_or_else(|| "没有父目录".to_string())?;
    let handle = open_dir_shared(parent)?;
    facts(handle.0).map_err(|code| format!("无法读取父目录（{code}）"))
}

fn final_path(handle: HANDLE) -> Result<String, u32> {
    final_path_flags(handle, 0)
}

fn final_path_flags(handle: HANDLE, flags: u32) -> Result<String, u32> {
    let mut buffer = vec![0u16; 1024];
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

fn path_exists(path: &str) -> bool {
    let attrs = unsafe { windows_sys::Win32::Storage::FileSystem::GetFileAttributesW(wide(path).as_ptr()) };
    attrs != windows_sys::Win32::Storage::FileSystem::INVALID_FILE_ATTRIBUTES
}

fn child_path(root: &str, leaf: &str) -> String {
    let mut root = root.trim_end_matches('\\').to_string();
    root.push('\\');
    root.push_str(leaf);
    root
}

fn extended(path: &str) -> String {
    if path.starts_with("\\\\?\\") {
        path.to_string()
    } else if let Some(rest) = path.strip_prefix("\\\\") {
        format!("\\\\?\\UNC\\{rest}")
    } else {
        format!("\\\\?\\{path}")
    }
}

fn save_journal(record: &Journal) -> Result<(), String> {
    let dir = index_dir();
    fs::create_dir_all(&dir).map_err(|error| format!("无法创建索引目录：{error}"))?;
    let body = render_journal(record);
    let mut hasher = Sha256::new();
    hasher.update(body.as_bytes());
    let seal = hex_bytes(hasher.finalize().as_slice());
    let text = format!("seal\t{seal}\n{body}");
    let tmp_name = format!("{}.{}.tmp", record.token, new_token().unwrap_or_else(|_| "tmp".to_string()));
    let tmp = dir.join(tmp_name);
    write_through(&tmp, text.as_bytes())?;
    let dest = dir.join(format!("{}.journal", record.token));
    let ok = unsafe {
        MoveFileExW(
            wide(tmp.to_str().unwrap_or_default()).as_ptr(),
            wide(dest.to_str().unwrap_or_default()).as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if ok == 0 {
        Err(format!("无法原子更新索引（{}）", unsafe { GetLastError() }))
    } else {
        Ok(())
    }
}

fn write_through(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let handle = unsafe {
        CreateFileW(
            wide(path.to_str().unwrap_or_default()).as_ptr(),
            FILE_GENERIC_WRITE | FILE_WRITE_DATA,
            0,
            std::ptr::null(),
            CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(format!("无法写入索引（{}）", unsafe { GetLastError() }));
    }
    let owned = Owned(handle);
    let mut wrote = 0u32;
    let ok = unsafe { WriteFile(owned.0, bytes.as_ptr(), bytes.len() as u32, &mut wrote, std::ptr::null_mut()) };
    if ok == 0 || wrote as usize != bytes.len() {
        return Err(format!("索引写入不完整（{}）", unsafe { GetLastError() }));
    }
    flush_handle(owned.0)?;
    Ok(())
}

fn load_journal(token: &str) -> Result<Journal, String> {
    if !token_ok(token) {
        return Err("操作标识无效".to_string());
    }
    let path = index_dir().join(format!("{token}.journal"));
    let text = fs::read_to_string(&path).map_err(|error| format!("无法读取索引：{error}"))?;
    let Some((seal_line, body)) = text.split_once('\n') else {
        return Err("索引缺少校验".to_string());
    };
    let Some(seal) = seal_line.strip_prefix("seal\t") else {
        return Err("索引缺少校验".to_string());
    };
    let mut hasher = Sha256::new();
    hasher.update(body.as_bytes());
    if hex_bytes(hasher.finalize().as_slice()) != seal {
        return Err("索引校验不一致，未根据该记录移动文件".to_string());
    }
    accept_loaded(token, parse_journal(body)?)
}

fn render_journal(record: &Journal) -> String {
    let mut lines = vec![
        format!("token\t{}", record.token),
        format!("library\t{}", record.library_id),
        format!("day\t{}", record.day_key),
        format!("root_volume\t{}", record.root_volume),
        format!("root_file\t{:032x}", record.root_file),
        format!("root_open\t{}", record.root_open),
        format!("root_display\t{}", record.root_display),
        format!("work\t{}", record.work),
        format!("restore\t{}", record.restore),
        format!("work_volume\t{}", record.work_volume),
        format!("work_file\t{:032x}", record.work_file),
        format!("restore_volume\t{}", record.restore_volume),
        format!("restore_file\t{:032x}", record.restore_file),
    ];
    for item in &record.items {
        lines.push("item".to_string());
        lines.push(format!("relative\t{}", item.relative));
        lines.push(format!("photo\t{}", item.photo));
        lines.push(format!("display\t{}", item.display));
        lines.push(format!("stage\t{}", item.stage));
        lines.push(format!("volume\t{}", item.volume));
        lines.push(format!("file\t{:032x}", item.file_id));
        lines.push(format!("size\t{}", item.size));
        lines.push(format!("modified\t{}", item.modified));
        lines.push(format!("changed\t{}", item.changed));
        lines.push(format!("content\t{}", item.content));
        lines.push(format!("sha\t{}", item.sha));
        lines.push(format!("copy_volume\t{}", item.copy_volume));
        lines.push(format!("copy_file\t{:032x}", item.copy_file));
        lines.push(format!("staged_path\t{}", item.staged_path));
        lines.push(format!("recycle_parsing\t{}", item.recycle_parsing));
        lines.push(format!("recycle_pidl\t{}", item.recycle_pidl));
        lines.push(format!("pre_flags\t{}", item.pre_flags));
        lines.push(format!("post_hr\t{}", item.post_hr));
        lines.push(format!("note\t{}", item.note.replace(['\n', '\r'], " ")));
        lines.push(format!("original_path\t{}", item.original_path));
    }
    lines.join("\n")
}

fn parse_journal(body: &str) -> Result<Journal, String> {
    let mut record = Journal {
        token: String::new(),
        library_id: String::new(),
        day_key: String::new(),
        root_volume: 0,
        root_file: 0,
        root_open: String::new(),
        root_display: String::new(),
        work: String::new(),
        restore: String::new(),
        work_volume: 0,
        work_file: 0,
        restore_volume: 0,
        restore_file: 0,
        items: Vec::new(),
    };
    let mut current: Option<ItemRec> = None;
    for line in body.lines() {
        if line == "item" {
            if let Some(item) = current.take() {
                record.items.push(item);
            }
            current = Some(empty_item());
            continue;
        }
        let Some((key, value)) = line.split_once('\t') else {
            continue;
        };
        if let Some(item) = current.as_mut() {
            match key {
                "relative" => item.relative = value.to_string(),
                "photo" => item.photo = value.to_string(),
                "display" => item.display = value.to_string(),
                "stage" => item.stage = value.to_string(),
                "volume" => item.volume = value.parse().unwrap_or(0),
                "file" => item.file_id = u128::from_str_radix(value, 16).unwrap_or(0),
                "size" => item.size = value.parse().unwrap_or(0),
                "modified" => item.modified = value.to_string(),
                "changed" => item.changed = value.to_string(),
                "content" => item.content = value.parse().unwrap_or(0),
                "sha" => item.sha = value.to_string(),
                "copy_volume" => item.copy_volume = value.parse().unwrap_or(0),
                "copy_file" => item.copy_file = u128::from_str_radix(value, 16).unwrap_or(0),
                "staged_path" => item.staged_path = value.to_string(),
                "recycle_parsing" => item.recycle_parsing = value.to_string(),
                "recycle_pidl" => item.recycle_pidl = value.to_string(),
                "pre_flags" => item.pre_flags = value.parse().unwrap_or(0),
                "post_hr" => item.post_hr = value.parse().unwrap_or(0),
                "note" => item.note = value.to_string(),
                "original_path" => item.original_path = value.to_string(),
                _ => {}
            }
        } else {
            match key {
                "token" => record.token = value.to_string(),
                "library" => record.library_id = value.to_string(),
                "day" => record.day_key = value.to_string(),
                "root_volume" => record.root_volume = value.parse().unwrap_or(0),
                "root_file" => record.root_file = u128::from_str_radix(value, 16).unwrap_or(0),
                "root_open" => record.root_open = value.to_string(),
                "root_display" => record.root_display = value.to_string(),
                "work" => record.work = value.to_string(),
                "restore" => record.restore = value.to_string(),
                "work_volume" => record.work_volume = value.parse().unwrap_or(0),
                "work_file" => record.work_file = u128::from_str_radix(value, 16).unwrap_or(0),
                "restore_volume" => record.restore_volume = value.parse().unwrap_or(0),
                "restore_file" => record.restore_file = u128::from_str_radix(value, 16).unwrap_or(0),
                _ => {}
            }
        }
    }
    if let Some(item) = current {
        record.items.push(item);
    }
    if !token_ok(&record.token) {
        return Err("索引缺少操作标识".to_string());
    }
    Ok(record)
}

fn accept_loaded(token: &str, record: Journal) -> Result<Journal, String> {
    if record.token != token {
        return Err("索引标识与文件名不一致，未移动".to_string());
    }
    for item in &record.items {
        if !crate::trash::is_direct_child(&item.relative) {
            return Err("索引叶名不受控，未移动".to_string());
        }
    }
    if !record.work.is_empty() {
        controlled_dir(&record.work, token, "work")?;
    }
    if !record.restore.is_empty() {
        controlled_dir(&record.restore, token, "restore")?;
    }
    Ok(record)
}

fn empty_item() -> ItemRec {
    ItemRec {
        relative: String::new(),
        photo: String::new(),
        display: String::new(),
        stage: String::new(),
        volume: 0,
        file_id: 0,
        size: 0,
        modified: String::new(),
        changed: String::new(),
        content: 0,
        sha: String::new(),
        copy_volume: 0,
        copy_file: 0,
        staged_path: String::new(),
        recycle_parsing: String::new(),
        recycle_pidl: String::new(),
        pre_flags: 0,
        post_hr: 0,
        note: String::new(),
        original_path: String::new(),
    }
}

fn describe_record(record: &Journal) -> Vec<String> {
    let protect = reported_protect_dir(record);
    let mut lines = vec![format!(
        "操作 {} 图库 {} 日期 {} 保护目录 {}",
        record.token,
        record.library_id,
        record.day_key,
        if protect.is_empty() { "无".to_string() } else { protect }
    )];
    for item in &record.items {
        let observed = staged_on_disk(record, item);
        let crashed = item.stage == "recycled" && observed.is_some();
        let pending = crashed || !matches!(item.stage.as_str(), "restored" | "stopped" | "new");
        let where_staged = observed.unwrap_or_else(|| "无".to_string());
        let extra = if crashed {
            "日志仍为 recycled，原件已按身份和校验在保护目录，可显式放回，未自动移动"
        } else {
            ""
        };
        lines.push(format!(
            "{} {} 阶段 {} 大小 {} 原路径 {} 暂存 {} 回收副本 {} {} {}",
            if pending { "未完成" } else { "已结束" },
            item.relative,
            item.stage,
            item.size,
            item.original_path,
            where_staged,
            if item.recycle_parsing.is_empty() { "无".to_string() } else { item.recycle_parsing.clone() },
            item.note,
            extra
        ));
    }
    lines
}

fn token_ok(token: &str) -> bool {
    token.len() >= 16 && token.chars().all(|character| character.is_ascii_hexdigit())
}

fn normalize_path(path: &str) -> String {
    let mut text = path.replace('/', "\\");
    if let Some(rest) = text.strip_prefix("\\\\?\\UNC\\") {
        text = format!("\\\\{rest}");
    } else if let Some(rest) = text.strip_prefix("\\\\?\\") {
        text = rest.to_string();
    }
    text.trim_end_matches('\\').to_ascii_lowercase()
}

fn controlled_dir(path: &str, token: &str, kind: &str) -> Result<(), String> {
    if !token_ok(token) || path.contains("..") || path.contains(['\n', '\r']) {
        return Err("保护路径不受控".to_string());
    }
    let norm = normalize_path(path);
    let marker = format!("\\pickpick-protect\\{token}\\{kind}").to_ascii_lowercase();
    if !norm.ends_with(&marker) {
        return Err(format!("路径不在本次{kind}目录内"));
    }
    Ok(())
}

fn controlled_child(dir: &str, token: &str, leaf: &str) -> Result<String, String> {
    controlled_dir(dir, token, "restore")?;
    if !crate::trash::is_direct_child(leaf) {
        return Err("叶名不受控，未移动".to_string());
    }
    Ok(child_path(dir, leaf))
}

fn same_controlled_path(left: &str, right: &str) -> bool {
    normalize_path(left) == normalize_path(right)
}

fn reported_protect_dir(record: &Journal) -> String {
    if controlled_dir(&record.restore, &record.token, "restore").is_err() {
        String::new()
    } else {
        record.restore.clone()
    }
}

fn staged_on_disk(record: &Journal, item: &ItemRec) -> Option<String> {
    if item.sha.is_empty() || item.volume != record.root_volume {
        return None;
    }
    let path = controlled_child(&record.restore, &record.token, &item.relative).ok()?;
    let handle = open_original(&path).ok()?;
    let live = facts(handle.0).ok()?;
    if live.reparse || !live.regular || live.links != 1 || live.volume != item.volume || live.file_id != item.file_id || live.size != item.size {
        return None;
    }
    let parent = parent_facts(&path).ok()?;
    if parent.reparse || parent.volume != record.restore_volume || parent.file_id != record.restore_file {
        return None;
    }
    let digest = hash_handle(handle.0).ok()?;
    if hex_bytes(&digest) != item.sha {
        return None;
    }
    Some(path)
}

fn recycle_still_matches(item: &ItemRec) -> Result<(), String> {
    if item.sha.is_empty() || item.recycle_parsing.is_empty() || item.recycle_pidl.len() < 4 {
        return Err("缺少已落盘的回收凭据，未移动原件".to_string());
    }
    if item.recycle_parsing.contains("..") || item.recycle_parsing.contains(['\n', '\r']) {
        return Err("回收凭据路径不受控，未移动原件".to_string());
    }
    if item.pre_flags & TSF_DELETE_RECYCLE_IF_POSSIBLE == 0 || !post_delete_succeeded(item.post_hr) {
        return Err("回收凭据不是精确成功的回收回调，未移动原件".to_string());
    }
    let handle = open_copy_shared(&item.recycle_parsing).map_err(|error| format!("无法复核回收站副本：{error}"))?;
    let live = facts(handle.0).map_err(|code| format!("无法读取回收站副本（{code}）"))?;
    if live.reparse || !live.regular || live.size != item.size {
        return Err("回收站副本与已落盘凭据不一致，未移动原件".to_string());
    }
    let digest = hash_handle(handle.0)?;
    if hex_bytes(&digest) != item.sha {
        return Err("回收站副本内容与已落盘校验不一致，未移动原件".to_string());
    }
    Ok(())
}

fn status_of(item: &ItemRec) -> TrashFileStatus {
    match item.stage.as_str() {
        "staged" | "restored" => TrashFileStatus::Moved {
            result_path: Some(if item.stage == "restored" {
                item.original_path.clone()
            } else {
                item.staged_path.clone()
            }),
            target_available: true,
        },
        "stopped" | "new" => TrashFileStatus::Unprocessed {
            reason: if item.note.is_empty() { "未处理".to_string() } else { item.note.clone() },
        },
        "intent" | "copied" => TrashFileStatus::Failed {
            message: if item.note.is_empty() { "原件未移入保护目录".to_string() } else { item.note.clone() },
        },
        _ => TrashFileStatus::NeedsVerification {
            message: if item.note.is_empty() { "结果待核实".to_string() } else { item.note.clone() },
        },
    }
}

fn report_item(record: &Journal, item: &ItemRec, status: TrashFileStatus, note: &str) -> ProtectFileReport {
    ProtectFileReport {
        photo_id: item.photo.clone(),
        display_name: item.display.clone(),
        relative_name: item.relative.clone(),
        original_path: item.original_path.clone(),
        status,
        stage: item.stage.clone(),
        staged_path: item.staged_path.clone(),
        recycle_parsing: item.recycle_parsing.clone(),
        work_dir: record.work.clone(),
        restore_dir: record.restore.clone(),
        byte_size: item.size,
        sha256: item.sha.clone(),
        pre_flags: item.pre_flags,
        post_hr: item.post_hr,
        note: note.to_string(),
    }
}

fn untouched(target: &ProtectTarget, stage: &str, note: &str) -> ProtectFileReport {
    ProtectFileReport {
        photo_id: target.photo_id.clone(),
        display_name: target.display_name.clone(),
        relative_name: target.relative_name.clone(),
        original_path: target.original_path.clone(),
        status: TrashFileStatus::Unprocessed { reason: note.to_string() },
        stage: stage.to_string(),
        staged_path: String::new(),
        recycle_parsing: String::new(),
        work_dir: String::new(),
        restore_dir: String::new(),
        byte_size: target.byte_size,
        sha256: String::new(),
        pre_flags: 0,
        post_hr: 0,
        note: note.to_string(),
    }
}

fn failed_report(relative: &str, message: &str) -> ProtectFileReport {
    ProtectFileReport {
        photo_id: String::new(),
        display_name: String::new(),
        relative_name: relative.to_string(),
        original_path: String::new(),
        status: TrashFileStatus::Failed { message: message.to_string() },
        stage: "review".to_string(),
        staged_path: String::new(),
        recycle_parsing: String::new(),
        work_dir: String::new(),
        restore_dir: String::new(),
        byte_size: 0,
        sha256: String::new(),
        pre_flags: 0,
        post_hr: 0,
        note: message.to_string(),
    }
}

fn instant_text(instant: Option<FileInstant>) -> String {
    match instant {
        Some(instant) => format!("{}.{}", instant.seconds, instant.nanoseconds),
        None => "-".to_string(),
    }
}

fn hex_bytes(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn wide(text: &str) -> Vec<u16> {
    std::ffi::OsStr::new(text).encode_wide().chain(std::iter::once(0)).collect()
}

fn wide_slice(buffer: &[u16]) -> String {
    let end = buffer.iter().position(|unit| *unit == 0).unwrap_or(buffer.len());
    String::from_utf16_lossy(&buffer[..end])
}
