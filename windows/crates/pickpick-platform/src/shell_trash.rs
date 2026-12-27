// version: 1.0
// author: wilbur
// decription: IFileOperation 移入回收站与按记录放回

//! `DeleteItem` 使用的标志必须同时带 `FOF_ALLOWUNDO`、`FOF_NOCONFIRMATION`、`FOF_SILENT`。
//! 不多加会把文件直接抹掉或在冲突时改名的标志。
//!
//! 放回只用删除时记下的回收站解析路径。原路径已经有文件就让这一份失败，不覆盖。
//! 匹配不到回收站项就记待核实，不猜 `$R` 文件名。

use std::collections::BTreeSet;
use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use pickpick_core::TrashRestoreFileStatus;
use pickpick_rules::{recycle_operation_flags_valid, FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_SILENT};
use windows_sys::core::GUID;
use windows_sys::Win32::Foundation::{GetLastError, ERROR_FILE_NOT_FOUND, ERROR_INVALID_NAME, ERROR_PATH_NOT_FOUND};
use windows_sys::Win32::Storage::FileSystem::{GetFileAttributesW, INVALID_FILE_ATTRIBUTES};
use windows_sys::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
};
use windows_sys::Win32::UI::Shell::Common::ITEMIDLIST;
use windows_sys::Win32::UI::Shell::{
    ILCombine, ILFree, SHBindToParent, SHChangeNotify, SHCreateItemFromParsingName, SHGetDesktopFolder,
    SHGetNameFromIDList, SHGetSpecialFolderLocation, CSIDL_BITBUCKET, FOF_NOERRORUI, FOF_RENAMEONCOLLISION,
    FOF_WANTNUKEWARNING, SHCNE_DELETE, SHCNF_PATHW, SHCONTF_FOLDERS, SHCONTF_INCLUDEHIDDEN, SHCONTF_NONFOLDERS,
    SIGDN_DESKTOPABSOLUTEPARSING,
};

use crate::trash::TrashMove;
use crate::trash::TrashMoveEffect;

const RPC_E_CHANGED_MODE: i32 = 0x8001_0106u32 as i32;
const VT_LPWSTR: u16 = 31;
const VT_BSTR: u16 = 8;

/// 传给 `IFileOperation::SetOperationFlags` 的删除标志。只含那三位。
pub const SHELL_DELETE_FLAGS: u32 = windows_sys::Win32::UI::Shell::FOF_ALLOWUNDO
    | windows_sys::Win32::UI::Shell::FOF_NOCONFIRMATION
    | windows_sys::Win32::UI::Shell::FOF_SILENT;

const SHELL_RESTORE_FLAGS: u32 = windows_sys::Win32::UI::Shell::FOF_SILENT
    | windows_sys::Win32::UI::Shell::FOF_NOCONFIRMATION
    | windows_sys::Win32::UI::Shell::FOF_NOERRORUI;

const CLSID_FILE_OPERATION: GUID = GUID {
    data1: 0x3AD0_5575,
    data2: 0x8857,
    data3: 0x4850,
    data4: [0x92, 0x77, 0x11, 0xB8, 0x5B, 0xDB, 0x8E, 0x09],
};
const IID_FILE_OPERATION: GUID = GUID {
    data1: 0x947A_AB5F,
    data2: 0x0A5C,
    data3: 0x4C13,
    data4: [0xB4, 0xD6, 0x4B, 0xF7, 0x83, 0x6F, 0xC9, 0xF8],
};
const IID_SHELL_ITEM: GUID = GUID {
    data1: 0x4382_6D1E,
    data2: 0xE718,
    data3: 0x42EE,
    data4: [0xBC, 0x55, 0xA1, 0xE2, 0x61, 0xC3, 0x7B, 0xFE],
};
const IID_SHELL_FOLDER: GUID = GUID {
    data1: 0x0002_14E6,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};
const IID_SHELL_FOLDER2: GUID = GUID {
    data1: 0x93F2_F68C,
    data2: 0x1D1B,
    data3: 0x11D3,
    data4: [0xA3, 0x0E, 0x00, 0xC0, 0x4F, 0x79, 0xAB, 0xD1],
};
const SHGDN_NORMAL: u32 = 0;
const SHGDN_INFOLDER: u32 = 0x1;
const STRRET_WSTR: u32 = 0;
const STRRET_CSTR: u32 = 2;

#[repr(C)]
struct PropertyKey {
    fmtid: GUID,
    pid: u32,
}

#[repr(C)]
struct PropVariant {
    vt: u16,
    reserved1: u16,
    reserved2: u16,
    reserved3: u16,
    blob: [u64; 2],
}

#[repr(C)]
struct StrRet {
    kind: u32,
    pad: u32,
    pointer: *mut u16,
    rest: [u8; 252],
}

const PKEY_RECYCLE_DELETED_FROM: PropertyKey = PropertyKey {
    fmtid: GUID {
        data1: 0x9B17_4B33,
        data2: 0x40FF,
        data3: 0x11D2,
        data4: [0xA2, 0x7E, 0x00, 0xC0, 0x4F, 0xC3, 0x08, 0x71],
    },
    pid: 2,
};

#[link(name = "ole32")]
extern "system" {
    fn PropVariantClear(value: *mut PropVariant) -> i32;
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct RecycleEntry {
    parsing: String,
    original: String,
    file_name: String,
}

struct ComGuard {
    uninit: bool,
}

impl ComGuard {
    fn enter() -> Result<Self, String> {
        let hr = unsafe { CoInitializeEx(std::ptr::null(), COINIT_APARTMENTTHREADED as u32) };
        if hr < 0 && hr != RPC_E_CHANGED_MODE {
            return Err(format!("无法初始化 COM：{hr:#x}"));
        }
        Ok(Self {
            uninit: hr != RPC_E_CHANGED_MODE,
        })
    }
}

impl Drop for ComGuard {
    fn drop(&mut self) {
        if self.uninit {
            unsafe { CoUninitialize() };
        }
    }
}

struct ComPtr(*mut c_void);

impl Drop for ComPtr {
    fn drop(&mut self) {
        if self.0.is_null() {
            return;
        }
        unsafe {
            let release = vtable_fn::<unsafe extern "system" fn(*mut c_void) -> u32>(self.0, 2);
            release(self.0);
        }
    }
}

fn on_sta<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::spawn(work)
        .join()
        .unwrap_or_else(|payload| std::panic::resume_unwind(payload))
}

pub fn shell_delete_flags() -> u32 {
    SHELL_DELETE_FLAGS
}

/// 把一个文件移入系统回收站，并记下回收站里新出现的那一项。
pub fn shell_recycle_move(request: &TrashMove) -> TrashMoveEffect {
    let path = request.path.to_string();
    let name = request.relative_name.to_string();
    on_sta(move || delete_owned(&path, &name))
}

/// 用记录的回收站项放回原路径。原路径被占用时失败，不调用会覆盖的移动。
pub fn shell_restore_recorded(
    relative_name: &str,
    original_path: &str,
    recycle_path: Option<&str>,
) -> TrashRestoreFileStatus {
    let relative_name = relative_name.to_string();
    let original_path = original_path.to_string();
    let recycle_path = recycle_path.map(str::to_string);
    on_sta(move || restore_owned(&relative_name, &original_path, recycle_path.as_deref()))
}

fn delete_owned(path: &str, name: &str) -> TrashMoveEffect {
    let _com = match ComGuard::enter() {
        Ok(guard) => guard,
        Err(message) => return TrashMoveEffect::Failed(format!("{name}：{message}")),
    };
    let before = list_recycle().ok();
    let deleted = match recycle_delete(path) {
        Ok(()) => true,
        Err(message) => {
            return if path_exists(path).unwrap_or(true) {
                TrashMoveEffect::Failed(format!("{name}：移入废纸篓失败（{message}）"))
            } else {
                TrashMoveEffect::NeedsVerification(format!(
                    "{name}：系统返回错误（{message}），但原路径已不存在，请打开回收站核对"
                ))
            };
        }
    };
    let _ = deleted;
    if path_exists(path).unwrap_or(true) {
        return TrashMoveEffect::NeedsVerification(format!("{name}：系统报告已移入，但原路径仍存在，请核对"));
    }
    let Some(before) = before else {
        return TrashMoveEffect::Moved { recycle_path: None };
    };
    let before_names: BTreeSet<String> = before.into_iter().map(|item| item.parsing).collect();
    for _ in 0..8 {
        let after = match list_recycle() {
            Ok(items) => items,
            Err(_) => return TrashMoveEffect::Moved { recycle_path: None },
        };
        if let Some(index) = match_new_recycle_item(path, name, &before_names, &after) {
            return TrashMoveEffect::Moved {
                recycle_path: Some(after[index].parsing.clone()),
            };
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
    }
    TrashMoveEffect::Moved { recycle_path: None }
}

fn restore_owned(relative_name: &str, original_path: &str, recycle_path: Option<&str>) -> TrashRestoreFileStatus {
    let exists = match path_exists(original_path) {
        Ok(value) => value,
        Err(message) => {
            return TrashRestoreFileStatus::Failed {
                message: format!("{relative_name}：无法核对原位置（{message}）"),
            };
        }
    };
    if let Some(message) = restore_block_reason(relative_name, original_path, recycle_path, exists) {
        return TrashRestoreFileStatus::Failed { message };
    }
    let recycle_path = recycle_path.unwrap_or("");
    let _com = match ComGuard::enter() {
        Ok(guard) => guard,
        Err(message) => {
            return TrashRestoreFileStatus::Failed {
                message: format!("{relative_name}：{message}"),
            };
        }
    };
    let exists_again = match path_exists(original_path) {
        Ok(value) => value,
        Err(message) => {
            return TrashRestoreFileStatus::Failed {
                message: format!("{relative_name}：无法核对原位置（{message}）"),
            };
        }
    };
    if exists_again {
        return TrashRestoreFileStatus::Failed {
            message: format!("{relative_name}：原位置已存在同名文件，未覆盖"),
        };
    }
    if let Err(message) = recycle_restore(recycle_path, original_path) {
        return TrashRestoreFileStatus::Failed {
            message: format!("{relative_name}：放回原处失败（{message}）"),
        };
    }
    match path_exists(original_path) {
        Ok(true) => TrashRestoreFileStatus::Restored,
        Ok(false) => TrashRestoreFileStatus::Failed {
            message: format!("{relative_name}：放回后原路径仍不存在，请核对"),
        },
        Err(message) => TrashRestoreFileStatus::Failed {
            message: format!("{relative_name}：放回后无法核对原路径（{message}）"),
        },
    }
}

/// 不访问磁盘的放回拒绝条件。原路径被占用时调用方不得再 `MoveItem`。
pub fn restore_block_reason(
    relative_name: &str,
    original_path: &str,
    recycle_path: Option<&str>,
    destination_exists: bool,
) -> Option<String> {
    if relative_name.is_empty()
        || relative_name == "."
        || relative_name == ".."
        || relative_name.contains('\\')
        || relative_name.contains('/')
        || relative_name.contains(':')
    {
        return Some(format!("{relative_name}：原路径不属于当前根目录，未放回"));
    }
    let Some(file_name) = file_name_of(original_path) else {
        return Some(format!("{relative_name}：原路径无效，未放回"));
    };
    if !file_name.eq_ignore_ascii_case(relative_name) {
        return Some(format!("{relative_name}：原路径不属于当前根目录，未放回"));
    }
    if let Some(recycle_path) = recycle_path {
        if !recycle_path.is_empty() && normalize_path(recycle_path) == normalize_path(original_path) {
            return Some(format!("{relative_name}：原位置与废纸篓位置相同，未执行放回"));
        }
    }
    if recycle_path.map(str::is_empty).unwrap_or(true) {
        return Some(format!("{relative_name}：没有记录到回收站项，未放回"));
    }
    if destination_exists {
        return Some(format!("{relative_name}：原位置已存在同名文件，未覆盖"));
    }
    None
}

fn recycle_delete(path: &str) -> Result<(), String> {
    let flags = SHELL_DELETE_FLAGS;
    if !recycle_operation_flags_valid(flags) || flags != (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT) {
        return Err("回收站标志不合法".to_string());
    }
    if flags & (FOF_RENAMEONCOLLISION | FOF_WANTNUKEWARNING | FOF_NOERRORUI) != 0 {
        return Err("删除标志含有不允许的位".to_string());
    }
    let operation = create_operation()?;
    unsafe {
        let set_flags = vtable_fn::<unsafe extern "system" fn(*mut c_void, u32) -> i32>(operation.0, 5);
        let delete_item =
            vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void) -> i32>(operation.0, 18);
        let perform = vtable_fn::<unsafe extern "system" fn(*mut c_void) -> i32>(operation.0, 21);
        let aborted = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut i32) -> i32>(operation.0, 22);
        let flag_hr = set_flags(operation.0, flags);
        if flag_hr < 0 {
            return Err(format!("无法设置回收站标志 {flag_hr:#x}"));
        }
        let item = shell_item_from_path(path)?;
        let delete_hr = delete_item(operation.0, item.0, std::ptr::null_mut());
        if delete_hr < 0 {
            return Err(format!("DeleteItem {delete_hr:#x}"));
        }
        let perform_hr = perform(operation.0);
        if perform_hr < 0 {
            return Err(format!("PerformOperations {perform_hr:#x}"));
        }
        let mut any = 0;
        let abort_hr = aborted(operation.0, &mut any);
        if abort_hr < 0 {
            return Err(format!("无法确认回收站操作是否完成 {abort_hr:#x}"));
        }
        if any != 0 {
            return Err("回收站操作被中止".to_string());
        }
    }
    notify_deleted(path);
    Ok(())
}

fn recycle_restore(recycle_path: &str, original_path: &str) -> Result<(), String> {
    let flags = SHELL_RESTORE_FLAGS;
    if flags & FOF_RENAMEONCOLLISION != 0 || flags & FOF_WANTNUKEWARNING != 0 {
        return Err("放回标志不允许改名或永久删除".to_string());
    }
    let Some(parent) = parent_dir(original_path) else {
        return Err("原路径没有父目录".to_string());
    };
    let Some(new_name) = file_name_of(original_path) else {
        return Err("原路径没有文件名".to_string());
    };
    let operation = create_operation()?;
    unsafe {
        let set_flags = vtable_fn::<unsafe extern "system" fn(*mut c_void, u32) -> i32>(operation.0, 5);
        let move_item = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void, *const u16, *mut c_void) -> i32>(
            operation.0,
            14,
        );
        let perform = vtable_fn::<unsafe extern "system" fn(*mut c_void) -> i32>(operation.0, 21);
        let flag_hr = set_flags(operation.0, flags);
        if flag_hr < 0 {
            return Err(format!("无法设置放回标志 {flag_hr:#x}"));
        }
        let source = shell_item_from_path(recycle_path)?;
        let destination = shell_item_from_path(&parent)?;
        let wide_name = wide(new_name);
        let move_hr = move_item(operation.0, source.0, destination.0, wide_name.as_ptr(), std::ptr::null_mut());
        if move_hr < 0 {
            return Err(format!("MoveItem {move_hr:#x}"));
        }
        let perform_hr = perform(operation.0);
        if perform_hr < 0 {
            return Err(format!("PerformOperations {perform_hr:#x}"));
        }
    }
    Ok(())
}

fn create_operation() -> Result<ComPtr, String> {
    let mut operation: *mut c_void = std::ptr::null_mut();
    let hr = unsafe {
        CoCreateInstance(
            &CLSID_FILE_OPERATION,
            std::ptr::null_mut(),
            CLSCTX_INPROC_SERVER,
            &IID_FILE_OPERATION,
            &mut operation,
        )
    };
    if hr < 0 || operation.is_null() {
        return Err(format!("无法创建 IFileOperation：{hr:#x}"));
    }
    Ok(ComPtr(operation))
}

fn shell_item_from_path(path: &str) -> Result<ComPtr, String> {
    let wide_path = wide(path);
    let mut item: *mut c_void = std::ptr::null_mut();
    let hr = unsafe { SHCreateItemFromParsingName(wide_path.as_ptr(), std::ptr::null_mut(), &IID_SHELL_ITEM, &mut item) };
    if hr < 0 || item.is_null() {
        return Err(format!("无法打开壳项目：{hr:#x}"));
    }
    Ok(ComPtr(item))
}

fn list_recycle() -> Result<Vec<RecycleEntry>, String> {
    unsafe {
        let mut recycle_pidl: *mut ITEMIDLIST = std::ptr::null_mut();
        let location_hr = SHGetSpecialFolderLocation(std::ptr::null_mut(), CSIDL_BITBUCKET as i32, &mut recycle_pidl);
        if location_hr < 0 || recycle_pidl.is_null() {
            return Err(format!("无法打开回收站：{location_hr:#x}"));
        }
        let mut desktop: *mut c_void = std::ptr::null_mut();
        let desktop_hr = SHGetDesktopFolder(&mut desktop);
        if desktop_hr < 0 || desktop.is_null() {
            ILFree(recycle_pidl);
            return Err(format!("无法打开桌面壳：{desktop_hr:#x}"));
        }
        let desktop = ComPtr(desktop);
        let mut folder: *mut c_void = std::ptr::null_mut();
        let bind = vtable_fn::<unsafe extern "system" fn(*mut c_void, *const ITEMIDLIST, *mut c_void, *const GUID, *mut *mut c_void) -> i32>(
            desktop.0,
            5,
        );
        let bind_hr = bind(desktop.0, recycle_pidl, std::ptr::null_mut(), &IID_SHELL_FOLDER, &mut folder);
        if bind_hr < 0 || folder.is_null() {
            let mut parent: *mut c_void = std::ptr::null_mut();
            let mut child: *mut ITEMIDLIST = std::ptr::null_mut();
            let parent_hr = SHBindToParent(recycle_pidl, &IID_SHELL_FOLDER, &mut parent, &mut child);
            ILFree(recycle_pidl);
            if parent_hr < 0 || parent.is_null() {
                return Err(format!("无法绑定回收站：{bind_hr:#x}"));
            }
            if !child.is_null() {
                ILFree(child);
            }
            return read_folder(ComPtr(parent), std::ptr::null());
        }
        let entries = read_folder(ComPtr(folder), recycle_pidl);
        ILFree(recycle_pidl);
        entries
    }
}

unsafe fn read_folder(folder: ComPtr, recycle_pidl: *const ITEMIDLIST) -> Result<Vec<RecycleEntry>, String> {
    let enumerate = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut c_void, u32, *mut *mut c_void) -> i32>(folder.0, 4);
    let mut enumerator: *mut c_void = std::ptr::null_mut();
    let flags = (SHCONTF_FOLDERS | SHCONTF_NONFOLDERS | SHCONTF_INCLUDEHIDDEN) as u32;
    let enum_hr = enumerate(folder.0, std::ptr::null_mut(), flags, &mut enumerator);
    if enum_hr < 0 || enumerator.is_null() {
        return Err(format!("无法枚举回收站：{enum_hr:#x}"));
    }
    let enumerator = ComPtr(enumerator);
    let next = vtable_fn::<unsafe extern "system" fn(*mut c_void, u32, *mut *mut ITEMIDLIST, *mut u32) -> i32>(enumerator.0, 3);
    let mut entries = Vec::new();
    loop {
        let mut child: *mut ITEMIDLIST = std::ptr::null_mut();
        let mut fetched = 0u32;
        let next_hr = next(enumerator.0, 1, &mut child, &mut fetched);
        if next_hr != 0 || fetched == 0 || child.is_null() {
            break;
        }
        if let Some(entry) = read_entry(folder.0, recycle_pidl, child) {
            entries.push(entry);
        }
        ILFree(child);
    }
    Ok(entries)
}

unsafe fn read_entry(folder: *mut c_void, recycle_pidl: *const ITEMIDLIST, child: *const ITEMIDLIST) -> Option<RecycleEntry> {
    let absolute = if recycle_pidl.is_null() {
        std::ptr::null_mut()
    } else {
        ILCombine(recycle_pidl, child)
    };
    let parsing = if absolute.is_null() {
        String::new()
    } else {
        shell_parsing_name(absolute)
    };
    if !absolute.is_null() {
        ILFree(absolute);
    }
    if parsing.is_empty() {
        return None;
    }
    let file_name = folder_display_name(folder, child).unwrap_or_default();
    let folder_text = details_deleted_from(folder, child);
    let original = original_from_deleted_from(&folder_text, &file_name);
    Some(RecycleEntry {
        parsing,
        original,
        file_name,
    })
}

unsafe fn folder_display_name(folder: *mut c_void, child: *const ITEMIDLIST) -> Option<String> {
    let get_name = vtable_fn::<unsafe extern "system" fn(*mut c_void, *const ITEMIDLIST, u32, *mut StrRet) -> i32>(folder, 11);
    let mut value = StrRet {
        kind: 0,
        pad: 0,
        pointer: std::ptr::null_mut(),
        rest: [0; 252],
    };
    let hr = get_name(folder, child, SHGDN_NORMAL | SHGDN_INFOLDER, &mut value);
    if hr < 0 {
        return None;
    }
    if value.kind == STRRET_WSTR && !value.pointer.is_null() {
        return Some(take_wide(value.pointer));
    }
    if value.kind == STRRET_CSTR {
        let bytes = std::slice::from_raw_parts((&value.pointer as *const *mut u16).cast::<u8>(), 260);
        let end = bytes.iter().position(|byte| *byte == 0).unwrap_or(bytes.len());
        return Some(String::from_utf8_lossy(&bytes[..end]).into_owned());
    }
    None
}

unsafe fn details_deleted_from(folder: *mut c_void, child: *const ITEMIDLIST) -> String {
    let mut query: *mut c_void = std::ptr::null_mut();
    let qi = vtable_fn::<unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> i32>(folder, 0);
    if qi(folder, &IID_SHELL_FOLDER2, &mut query) < 0 || query.is_null() {
        return String::new();
    }
    let folder2 = ComPtr(query);
    let get_details = vtable_fn::<unsafe extern "system" fn(*mut c_void, *const ITEMIDLIST, *const PropertyKey, *mut PropVariant) -> i32>(
        folder2.0,
        17,
    );
    let mut value = PropVariant {
        vt: 0,
        reserved1: 0,
        reserved2: 0,
        reserved3: 0,
        blob: [0, 0],
    };
    let hr = get_details(folder2.0, child, &PKEY_RECYCLE_DELETED_FROM, &mut value);
    if hr < 0 {
        return String::new();
    }
    let text = prop_text(&value);
    PropVariantClear(&mut value);
    text
}

unsafe fn prop_text(value: &PropVariant) -> String {
    if value.vt != VT_LPWSTR && value.vt != VT_BSTR {
        return String::new();
    }
    let pointer = value.blob[0] as *const u16;
    if pointer.is_null() {
        String::new()
    } else {
        wide_to_string(pointer)
    }
}

unsafe fn shell_parsing_name(pidl: *const ITEMIDLIST) -> String {
    let mut name: *mut u16 = std::ptr::null_mut();
    let hr = SHGetNameFromIDList(pidl, SIGDN_DESKTOPABSOLUTEPARSING, &mut name);
    if hr < 0 || name.is_null() {
        return String::new();
    }
    take_wide(name)
}

fn notify_deleted(path: &str) {
    let wide_path = wide(path);
    unsafe {
        SHChangeNotify(SHCNE_DELETE as i32, SHCNF_PATHW, wide_path.as_ptr().cast(), std::ptr::null());
    }
}

fn match_new_recycle_item(
    deleted_path: &str,
    deleted_name: &str,
    before: &BTreeSet<String>,
    after: &[RecycleEntry],
) -> Option<usize> {
    let fresh: Vec<usize> = after
        .iter()
        .enumerate()
        .filter(|(_, item)| !item.parsing.is_empty() && !before.contains(&item.parsing))
        .map(|(index, _)| index)
        .collect();
    let wanted = normalize_path(deleted_path);
    let path_hits: Vec<usize> = fresh
        .iter()
        .copied()
        .filter(|&index| {
            let original = &after[index].original;
            !original.is_empty() && normalize_path(original) == wanted
        })
        .collect();
    if path_hits.len() == 1 {
        return Some(path_hits[0]);
    }
    if path_hits.len() > 1 {
        return None;
    }
    let wanted_name = deleted_name.to_ascii_lowercase();
    let name_hits: Vec<usize> = fresh
        .iter()
        .copied()
        .filter(|&index| after[index].file_name.eq_ignore_ascii_case(&wanted_name))
        .collect();
    if fresh.len() == 1 && name_hits.len() == 1 {
        return Some(name_hits[0]);
    }
    None
}

fn original_from_deleted_from(folder: &str, file_name: &str) -> String {
    let folder = folder.trim().trim_matches('"').trim_end_matches(['\\', '/']);
    if folder.is_empty() || file_name.is_empty() {
        return String::new();
    }
    let tail = file_name_of(folder).unwrap_or("");
    if tail.eq_ignore_ascii_case(file_name) {
        folder.to_string()
    } else {
        format!("{folder}\\{file_name}")
    }
}

fn normalize_path(path: &str) -> String {
    let mut text = path.replace('/', "\\");
    if let Some(rest) = text.strip_prefix("\\\\?\\UNC\\") {
        text = format!("\\\\{rest}");
    } else if let Some(rest) = text.strip_prefix("\\\\?\\") {
        text = rest.to_string();
    }
    while text.len() > 3 && text.ends_with('\\') {
        text.pop();
    }
    text.to_ascii_lowercase()
}

fn parent_dir(path: &str) -> Option<String> {
    let trimmed = path.trim_end_matches(['\\', '/']);
    let index = trimmed.rfind(['\\', '/'])?;
    if index == 0 {
        return None;
    }
    Some(trimmed[..index].to_string())
}

fn file_name_of(path: &str) -> Option<&str> {
    let trimmed = path.trim_end_matches(['\\', '/']);
    let name = trimmed.rsplit(['\\', '/']).next()?;
    if name.is_empty() || name == "." || name == ".." {
        None
    } else {
        Some(name)
    }
}

fn path_exists(path: &str) -> Result<bool, String> {
    let wide_path = wide(path);
    let attributes = unsafe { GetFileAttributesW(wide_path.as_ptr()) };
    if attributes != INVALID_FILE_ATTRIBUTES {
        return Ok(true);
    }
    let error = unsafe { GetLastError() };
    if error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND || error == ERROR_INVALID_NAME {
        return Ok(false);
    }
    Err(format!("GetFileAttributes {error}"))
}

fn wide(text: &str) -> Vec<u16> {
    Path::new(text).as_os_str().encode_wide().chain(std::iter::once(0)).collect()
}

unsafe fn take_wide(pointer: *mut u16) -> String {
    let text = wide_to_string(pointer);
    CoTaskMemFree(pointer.cast());
    text
}

unsafe fn wide_to_string(pointer: *const u16) -> String {
    if pointer.is_null() {
        return String::new();
    }
    let mut length = 0usize;
    while *pointer.add(length) != 0 {
        length += 1;
    }
    String::from_utf16_lossy(std::slice::from_raw_parts(pointer, length))
}

unsafe fn vtable_fn<T>(object: *mut c_void, index: usize) -> T {
    let table = *(object as *const *const usize);
    std::mem::transmute_copy(&*table.add(index))
}

#[cfg(test)]
mod tests {
    use super::*;
    use pickpick_rules::RECYCLE_DELETE_FLAGS;

    fn entry(parsing: &str, original: &str, file_name: &str) -> RecycleEntry {
        RecycleEntry {
            parsing: parsing.to_string(),
            original: original.to_string(),
            file_name: file_name.to_string(),
        }
    }

    #[test]
    fn delete_flags_are_exactly_allowundo_noconfirmation_and_silent() {
        assert_eq!(SHELL_DELETE_FLAGS, RECYCLE_DELETE_FLAGS);
        assert_eq!(SHELL_DELETE_FLAGS, FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT);
        assert_eq!(
            SHELL_DELETE_FLAGS,
            windows_sys::Win32::UI::Shell::FOF_ALLOWUNDO
                | windows_sys::Win32::UI::Shell::FOF_NOCONFIRMATION
                | windows_sys::Win32::UI::Shell::FOF_SILENT
        );
        assert!(recycle_operation_flags_valid(shell_delete_flags()));
        assert_eq!(shell_delete_flags() & FOF_ALLOWUNDO, FOF_ALLOWUNDO);
        assert_eq!(shell_delete_flags() & FOF_NOCONFIRMATION, FOF_NOCONFIRMATION);
        assert_eq!(shell_delete_flags() & FOF_SILENT, FOF_SILENT);
        assert_eq!(shell_delete_flags() & !(FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT), 0);
        assert_eq!(shell_delete_flags() & FOF_RENAMEONCOLLISION, 0);
        assert_eq!(shell_delete_flags() & FOF_WANTNUKEWARNING, 0);
        assert_eq!(shell_delete_flags() & FOF_NOERRORUI, 0);
        assert_eq!(SHELL_RESTORE_FLAGS & FOF_RENAMEONCOLLISION, 0);
    }

    #[test]
    fn occupied_original_path_is_refused_without_overwrite() {
        let message = restore_block_reason("a.JPG", r"C:\album\a.JPG", Some("::{recycle}\\item"), true).unwrap();
        assert!(message.contains("未覆盖"));
        assert!(message.contains("a.JPG"));
        assert!(restore_block_reason("a.JPG", r"C:\album\a.JPG", None, false)
            .unwrap()
            .contains("没有记录到回收站项"));
        assert!(restore_block_reason("a.JPG", r"C:\album\a.JPG", Some(""), false)
            .unwrap()
            .contains("没有记录到回收站项"));
        assert!(restore_block_reason("a.JPG", r"C:\album\a.JPG", Some("::{recycle}\\item"), false).is_none());
    }

    #[test]
    fn new_recycle_item_matches_original_path_and_does_not_guess() {
        let before = BTreeSet::from(["old".to_string()]);
        let after = vec![
            entry("old", r"C:\album\old.JPG", "old.JPG"),
            entry("new", r"C:\album\a.JPG", "a.JPG"),
        ];
        assert_eq!(match_new_recycle_item(r"C:\album\a.JPG", "a.JPG", &before, &after), Some(1));

        let ambiguous = vec![
            entry("one", r"C:\album\a.JPG", "a.JPG"),
            entry("two", r"D:\album\a.JPG", "a.JPG"),
        ];
        let empty = BTreeSet::new();
        let path_ambiguous = vec![
            entry("one", r"C:\album\a.JPG", "a.JPG"),
            entry("two", r"c:/album/a.JPG", "a.JPG"),
        ];
        assert_eq!(match_new_recycle_item(r"\\?\C:\album\a.JPG", "a.JPG", &empty, &path_ambiguous), None);

        let only_name = vec![entry("solo", "", "a.JPG")];
        assert_eq!(match_new_recycle_item(r"C:\album\a.JPG", "a.JPG", &empty, &only_name), Some(0));
        assert_eq!(match_new_recycle_item(r"C:\album\a.JPG", "a.JPG", &empty, &ambiguous), Some(0));
        assert_eq!(match_new_recycle_item(r"C:\album\missing.JPG", "missing.JPG", &before, &after), None);
    }
}
