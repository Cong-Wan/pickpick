// version: 1.0
// author: wilbur
// decription: 可替换的单选文件夹对话框

//! 正式界面以后调用 `system_folder_dialog`。它使用 `IFileOpenDialog`，
//! 只要文件夹，不允许多选。测试传入自己的函数，不会弹出窗口。

use std::path::PathBuf;

use windows_sys::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
};

use crate::failure::{failure, PlatformError};

pub type FolderPicker = fn() -> Result<Option<PathBuf>, PlatformError>;

pub fn pick_folder(picker: FolderPicker) -> Result<Option<PathBuf>, PlatformError> {
    picker()
}

const FOS_PICKFOLDERS: u32 = 0x20;
const FOS_FORCEFILESYSTEM: u32 = 0x40;
const FOS_PATHMUSTEXIST: u32 = 0x800;
const FOS_NOCHANGEDIR: u32 = 0x8;
const SIGDN_FILESYSPATH: u32 = 0x8005_8000;
const ERROR_CANCELLED: i32 = 0x8007_04C7u32 as i32;
const RPC_E_CHANGED_MODE: i32 = 0x8001_0106u32 as i32;

/// `IFileOpenDialog`，单选文件夹。取消返回 `Ok(None)`，不当成失败。
pub fn system_folder_dialog() -> Result<Option<PathBuf>, PlatformError> {
    unsafe { show_folder_dialog() }
}

unsafe fn show_folder_dialog() -> Result<Option<PathBuf>, PlatformError> {
    let init = CoInitializeEx(std::ptr::null(), COINIT_APARTMENTTHREADED as u32);
    let uninit = init != RPC_E_CHANGED_MODE;
    if init < 0 && init != RPC_E_CHANGED_MODE {
        return Err(failure(6, format!("无法初始化 COM：{init:#x}")));
    }
    let dialog = create_dialog();
    let result = match dialog {
        Ok(dialog) => show_dialog(dialog),
        Err(error) => Err(error),
    };
    if uninit {
        CoUninitialize();
    }
    result
}

unsafe fn create_dialog() -> Result<*mut std::ffi::c_void, PlatformError> {
    const CLSID_FILE_OPEN_DIALOG: windows_sys::core::GUID = windows_sys::core::GUID {
        data1: 0xDC1C_5A9C,
        data2: 0xE88A,
        data3: 0x4DDE,
        data4: [0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7],
    };
    const IID_FILE_OPEN_DIALOG: windows_sys::core::GUID = windows_sys::core::GUID {
        data1: 0xD57C_7288,
        data2: 0xD4AD,
        data3: 0x4768,
        data4: [0xBE, 0x02, 0x9D, 0x96, 0x95, 0x32, 0xD9, 0x60],
    };
    let mut dialog: *mut std::ffi::c_void = std::ptr::null_mut();
    let hr = CoCreateInstance(
        &CLSID_FILE_OPEN_DIALOG,
        std::ptr::null_mut(),
        CLSCTX_INPROC_SERVER,
        &IID_FILE_OPEN_DIALOG,
        &mut dialog,
    );
    if hr < 0 || dialog.is_null() {
        return Err(failure(6, format!("无法创建文件夹对话框：{hr:#x}")));
    }
    Ok(dialog)
}

unsafe fn show_dialog(dialog: *mut std::ffi::c_void) -> Result<Option<PathBuf>, PlatformError> {
    let vtbl = *(dialog as *const *const usize);
    let release: unsafe extern "system" fn(*mut std::ffi::c_void) -> u32 = std::mem::transmute(*vtbl.add(2));
    let show: unsafe extern "system" fn(*mut std::ffi::c_void, *mut std::ffi::c_void) -> i32 =
        std::mem::transmute(*vtbl.add(3));
    let set_options: unsafe extern "system" fn(*mut std::ffi::c_void, u32) -> i32 = std::mem::transmute(*vtbl.add(9));
    let get_result: unsafe extern "system" fn(*mut std::ffi::c_void, *mut *mut std::ffi::c_void) -> i32 =
        std::mem::transmute(*vtbl.add(20));
    let options = FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR;
    let option_hr = set_options(dialog, options);
    if option_hr < 0 {
        release(dialog);
        return Err(failure(6, format!("无法设置文件夹对话框：{option_hr:#x}")));
    }
    let show_hr = show(dialog, std::ptr::null_mut());
    if show_hr == ERROR_CANCELLED {
        release(dialog);
        return Ok(None);
    }
    if show_hr < 0 {
        release(dialog);
        return Err(failure(6, format!("文件夹对话框失败：{show_hr:#x}")));
    }
    let mut item: *mut std::ffi::c_void = std::ptr::null_mut();
    let result_hr = get_result(dialog, &mut item);
    if result_hr < 0 || item.is_null() {
        release(dialog);
        return Err(failure(6, format!("没有取到所选文件夹：{result_hr:#x}")));
    }
    let path = shell_path(item);
    let item_vtbl = *(item as *const *const usize);
    let release_item: unsafe extern "system" fn(*mut std::ffi::c_void) -> u32 = std::mem::transmute(*item_vtbl.add(2));
    release_item(item);
    release(dialog);
    path.map(Some)
}

unsafe fn shell_path(item: *mut std::ffi::c_void) -> Result<PathBuf, PlatformError> {
    let vtbl = *(item as *const *const usize);
    let get_display_name: unsafe extern "system" fn(*mut std::ffi::c_void, u32, *mut *mut u16) -> i32 =
        std::mem::transmute(*vtbl.add(5));
    let mut name: *mut u16 = std::ptr::null_mut();
    let hr = get_display_name(item, SIGDN_FILESYSPATH, &mut name);
    if hr < 0 || name.is_null() {
        return Err(failure(6, format!("无法读取所选文件夹路径：{hr:#x}")));
    }
    let mut length = 0usize;
    while *name.add(length) != 0 {
        length += 1;
        if length > 32_768 {
            CoTaskMemFree(name.cast());
            return Err(failure(6, "所选文件夹路径过长"));
        }
    }
    let text = String::from_utf16_lossy(std::slice::from_raw_parts(name, length));
    CoTaskMemFree(name.cast());
    if text.is_empty() {
        return Err(failure(6, "所选文件夹路径为空"));
    }
    Ok(PathBuf::from(text))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixed_album() -> Result<Option<PathBuf>, PlatformError> {
        Ok(Some(PathBuf::from(r"D:\album")))
    }

    fn cancelled() -> Result<Option<PathBuf>, PlatformError> {
        Ok(None)
    }

    #[test]
    fn replacement_picker_returns_without_the_system_dialog() {
        let selected = pick_folder(fixed_album).unwrap();
        assert_eq!(selected, Some(PathBuf::from(r"D:\album")));
        assert_eq!(pick_folder(cancelled).unwrap(), None);
    }
}
