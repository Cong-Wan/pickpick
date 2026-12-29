// version: 1.1
// author: wilbur
// decription: 只回收已核对的副本并重绑定回收项

//! `IFileOperation` 只接收保护目录里的副本。原件不交给 Shell。
//! 回调对象和 COM 指针留在本次 STA，跨线程只带回解析名、PIDL 字节和文件身份。
//! 应用放回不读取、不移动回收站里的副本。

use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use pickpick_core::TrashRestoreFileStatus;
use pickpick_rules::{post_delete_succeeded, recycle_operation_flags_valid, sink_observation_acceptable, RECYCLE_DELETE_FLAGS};
use sha2::{Digest, Sha256};
use windows_sys::core::GUID;
use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, GetFileInformationByHandleEx, ReadFile, SetFilePointerEx, FILE_ATTRIBUTE_REPARSE_POINT,
    FILE_BASIC_INFO, FILE_BEGIN, FILE_FLAG_OPEN_REPARSE_POINT, FILE_GENERIC_READ, FILE_ID_INFO, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_STANDARD_INFO, OPEN_EXISTING, FileBasicInfo, FileIdInfo, FileStandardInfo,
};
use windows_sys::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
};
use windows_sys::Win32::UI::Shell::Common::ITEMIDLIST;
use windows_sys::Win32::UI::Shell::{
    ILGetSize, SHCreateItemFromIDList, SHCreateItemFromParsingName, SHGetIDListFromObject, SIGDN_DESKTOPABSOLUTEPARSING,
};

use crate::identity::FileIdentity;
use crate::trash::{TrashMove, TrashMoveEffect};

const RPC_E_CHANGED_MODE: i32 = 0x8001_0106u32 as i32;
const S_OK: i32 = 0;
const E_FAIL: i32 = 0x8000_4005u32 as i32;
const E_NOINTERFACE: i32 = 0x8000_4002u32 as i32;
const E_POINTER: i32 = 0x8000_4003u32 as i32;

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
const IID_UNKNOWN: GUID = GUID {
    data1: 0,
    data2: 0,
    data3: 0,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};
const IID_PROGRESS_SINK: GUID = GUID {
    data1: 0x04B0_F1A7,
    data2: 0x9490,
    data3: 0x44BC,
    data4: [0x96, 0xE1, 0x42, 0x96, 0xA3, 0x12, 0x52, 0xE2],
};

pub const SHELL_DELETE_FLAGS: u32 = RECYCLE_DELETE_FLAGS;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CopyExpectation {
    pub final_path: String,
    pub volume_serial: u64,
    pub file_id: u128,
    pub byte_size: u64,
    pub sha256: [u8; 32],
    pub parent_volume: u64,
    pub parent_file_id: u128,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecycleProof {
    pub parsing_name: String,
    pub pidl: Vec<u8>,
    pub volume_serial: u64,
    pub file_id: u128,
    pub byte_size: u64,
    pub sha256: [u8; 32],
    pub pre_flags: u32,
    pub post_hr: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShellCopyOutcome {
    Verified(RecycleProof),
    Untouched(String),
    Unverified(String),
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

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe { CloseHandle(self.0) };
        }
    }
}

struct SinkState {
    expected_path: String,
    expected: CopyExpectation,
    handle: *const OwnedHandle,
    pre_count: u32,
    post_count: u32,
    pre_flags: u32,
    post_hr: i32,
    new_parsing: String,
    new_pidl: Vec<u8>,
    rejected: Option<String>,
    other_callbacks: u32,
}

#[repr(C)]
struct Sink {
    vtable: *const SinkVtable,
    refs: u32,
    state: *mut SinkState,
}

#[repr(C)]
struct SinkVtable {
    qi: unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> i32,
    add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
    release: unsafe extern "system" fn(*mut c_void) -> u32,
    start: unsafe extern "system" fn(*mut c_void) -> i32,
    finish: unsafe extern "system" fn(*mut c_void, i32) -> i32,
    pre_rename: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *const u16) -> i32,
    post_rename: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *const u16, i32, *mut c_void) -> i32,
    pre_move: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *mut c_void, *const u16) -> i32,
    post_move: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *mut c_void, *const u16, i32, *mut c_void) -> i32,
    pre_copy: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *mut c_void, *const u16) -> i32,
    post_copy: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *mut c_void, *const u16, i32, *mut c_void) -> i32,
    pre_delete: unsafe extern "system" fn(*mut c_void, u32, *mut c_void) -> i32,
    post_delete: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, i32, *mut c_void) -> i32,
    pre_new: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *const u16) -> i32,
    post_new: unsafe extern "system" fn(*mut c_void, u32, *mut c_void, *const u16, *const u16, u32, i32, *mut c_void) -> i32,
    update: unsafe extern "system" fn(*mut c_void, u32, u32) -> i32,
    reset_timer: unsafe extern "system" fn(*mut c_void) -> i32,
    pause_timer: unsafe extern "system" fn(*mut c_void) -> i32,
    resume_timer: unsafe extern "system" fn(*mut c_void) -> i32,
}

fn on_sta<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::spawn(work)
        .join()
        .unwrap_or_else(|payload| std::panic::resume_unwind(payload))
}

pub fn shell_delete_flags() -> u32 {
    SHELL_DELETE_FLAGS
}

/// 拒绝按原路径直接回收。产品路径只调用 [`shell_recycle_verified_copy`]。
pub fn shell_recycle_move(request: &TrashMove) -> TrashMoveEffect {
    let _ = request.path;
    TrashMoveEffect::Failed(format!(
        "{}：拒绝直接回收原路径，只允许回收同卷保护目录中的副本",
        request.relative_name
    ))
}

/// 应用放回不操作回收站物理项。调用方应归位保护目录中的暂存原件。
pub fn shell_restore_recorded(
    relative_name: &str,
    original_path: &str,
    recycle_path: Option<&str>,
) -> TrashRestoreFileStatus {
    let _ = (original_path, recycle_path);
    TrashRestoreFileStatus::Failed {
        message: format!("{relative_name}：应用放回不使用回收站里的副本，请从保护目录归位"),
    }
}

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
    if recycle_path.is_some() {
        return Some(format!("{relative_name}：应用放回不使用回收站项"));
    }
    if destination_exists {
        return Some(format!("{relative_name}：原位置已存在同名文件，未覆盖"));
    }
    let _ = original_path;
    None
}

pub(crate) fn shell_recycle_verified_copy(expected: CopyExpectation) -> ShellCopyOutcome {
    on_sta(move || recycle_on_sta(expected))
}

fn recycle_on_sta(expected: CopyExpectation) -> ShellCopyOutcome {
    let _com = match ComGuard::enter() {
        Ok(guard) => guard,
        Err(message) => return ShellCopyOutcome::Untouched(message),
    };
    if !recycle_operation_flags_valid(SHELL_DELETE_FLAGS) {
        return ShellCopyOutcome::Untouched("回收标志不合法".to_string());
    }
    let handle = match open_copy_handle(&expected.final_path) {
        Ok(handle) => handle,
        Err(message) => return ShellCopyOutcome::Untouched(message),
    };
    if let Err(message) = verify_open_copy(&handle, &expected) {
        return ShellCopyOutcome::Untouched(message);
    }
    let mut state = SinkState {
        expected_path: normalize_path(&expected.final_path),
        expected: expected.clone(),
        handle: &handle,
        pre_count: 0,
        post_count: 0,
        pre_flags: 0,
        post_hr: 1,
        new_parsing: String::new(),
        new_pidl: Vec::new(),
        rejected: None,
        other_callbacks: 0,
    };
    let operation = match create_operation() {
        Ok(operation) => operation,
        Err(message) => return ShellCopyOutcome::Untouched(message),
    };
    let sink = Box::new(Sink {
        vtable: &SINK_VTABLE,
        refs: 1,
        state: &mut state,
    });
    let sink_ptr = Box::into_raw(sink);
    let outcome = unsafe { perform_delete(operation.0, sink_ptr, &expected.final_path, &mut state) };
    let copy_gone = !path_exists(&expected.final_path);
    match outcome {
        Ok(()) => {
            if copy_gone {
                ShellCopyOutcome::Verified(proof_from(&state))
            } else {
                ShellCopyOutcome::Unverified("回调通过但副本路径仍在，未把原件提交到保护目录".to_string())
            }
        }
        Err(message) => {
            if copy_gone || state.new_pidl.is_empty() && state.post_count > 0 {
                ShellCopyOutcome::Unverified(message)
            } else {
                ShellCopyOutcome::Untouched(message)
            }
        }
    }
}

fn proof_from(state: &SinkState) -> RecycleProof {
    RecycleProof {
        parsing_name: state.new_parsing.clone(),
        pidl: state.new_pidl.clone(),
        volume_serial: state.expected.volume_serial,
        file_id: state.expected.file_id,
        byte_size: state.expected.byte_size,
        sha256: state.expected.sha256,
        pre_flags: state.pre_flags,
        post_hr: state.post_hr,
    }
}

unsafe fn perform_delete(
    operation: *mut c_void,
    sink: *mut Sink,
    copy_path: &str,
    state: &mut SinkState,
) -> Result<(), String> {
    let advise = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut c_void, *mut u32) -> i32>(operation, 3);
    let unadvise = vtable_fn::<unsafe extern "system" fn(*mut c_void, u32) -> i32>(operation, 4);
    let set_flags = vtable_fn::<unsafe extern "system" fn(*mut c_void, u32) -> i32>(operation, 5);
    let delete_item = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void) -> i32>(operation, 18);
    let perform = vtable_fn::<unsafe extern "system" fn(*mut c_void) -> i32>(operation, 21);
    let aborted = vtable_fn::<unsafe extern "system" fn(*mut c_void, *mut i32) -> i32>(operation, 22);
    let flag_hr = set_flags(operation, SHELL_DELETE_FLAGS);
    if flag_hr < 0 {
        release_sink(sink);
        return Err(format!("无法设置回收标志 {flag_hr:#x}"));
    }
    let mut cookie = 0u32;
    let advise_hr = advise(operation, sink.cast(), &mut cookie);
    if advise_hr < 0 {
        release_sink(sink);
        return Err(format!("无法登记回收回调 {advise_hr:#x}"));
    }
    let item = match shell_item_from_path(copy_path) {
        Ok(item) => item,
        Err(message) => {
            let _ = unadvise(operation, cookie);
            release_sink(sink);
            return Err(message);
        }
    };
    let delete_hr = delete_item(operation, item.0, std::ptr::null_mut());
    if delete_hr < 0 {
        let _ = unadvise(operation, cookie);
        release_sink(sink);
        return Err(format!("DeleteItem {delete_hr:#x}"));
    }
    let perform_hr = perform(operation);
    let mut any = 0i32;
    let abort_hr = aborted(operation, &mut any);
    let _ = unadvise(operation, cookie);
    release_sink(sink);
    if perform_hr < 0 {
        return Err(format!("PerformOperations {perform_hr:#x}"));
    }
    if abort_hr < 0 {
        return Err(format!("无法确认回收操作是否中止 {abort_hr:#x}"));
    }
    if let Some(message) = &state.rejected {
        return Err(message.clone());
    }
    if state.other_callbacks != 0 {
        return Err("回收过程中出现了删除以外的文件操作".to_string());
    }
    if let Err(message) = sink_observation_acceptable(
        state.pre_count,
        state.post_count,
        state.pre_flags,
        state.post_hr,
        !state.new_pidl.is_empty() && !state.new_parsing.is_empty(),
        any != 0,
    ) {
        return Err(message.to_string());
    }
    rebind_and_verify(state)
}

fn rebind_and_verify(state: &SinkState) -> Result<(), String> {
    let item = unsafe { rebind_pidl(&state.new_pidl)? };
    let parsing = unsafe { display_name(item.0)? };
    if normalize_path(&parsing) != normalize_path(&state.new_parsing) {
        return Err("重新绑定的解析名与回调记录不一致".to_string());
    }
    let parsed = unsafe { shell_item_from_path(&parsing)? };
    let parsed_name = unsafe { display_name(parsed.0)? };
    if normalize_path(&parsed_name) != normalize_path(&parsing) {
        return Err("按解析名重新绑定的回收项不一致".to_string());
    }
    let handle = open_copy_handle(&parsing).map_err(|message| format!("无法读取回收项：{message}"))?;
    let facts = read_facts(&handle).map_err(|code| format!("无法读取回收项身份（{code}）"))?;
    if facts.reparse || !facts.regular || facts.links != 1 {
        return Err("回收项不是单链接普通文件".to_string());
    }
    if facts.volume != state.expected.volume_serial || facts.file_id != state.expected.file_id {
        return Err("回收项的卷或文件身份与副本不一致".to_string());
    }
    if facts.size != state.expected.byte_size {
        return Err("回收项大小与副本不一致".to_string());
    }
    let digest = hash_handle(&handle).map_err(|code| format!("无法读取回收项内容（{code}）"))?;
    if digest != state.expected.sha256 {
        return Err("回收项内容与副本不一致".to_string());
    }
    Ok(())
}

unsafe fn rebind_pidl(bytes: &[u8]) -> Result<ComPtr, String> {
    validate_pidl(bytes)?;
    let mut item: *mut c_void = std::ptr::null_mut();
    let hr = SHCreateItemFromIDList(bytes.as_ptr().cast(), &IID_SHELL_ITEM, &mut item);
    if hr < 0 || item.is_null() {
        return Err(format!("无法按 PIDL 重新绑定回收项 {hr:#x}"));
    }
    Ok(ComPtr(item))
}

static SINK_VTABLE: SinkVtable = SinkVtable {
    qi: sink_qi,
    add_ref: sink_add,
    release: sink_release,
    start: sink_start,
    finish: sink_finish,
    pre_rename: sink_unexpected_rename,
    post_rename: sink_unexpected_post_rename,
    pre_move: sink_unexpected_move,
    post_move: sink_unexpected_post_move,
    pre_copy: sink_unexpected_copy,
    post_copy: sink_unexpected_post_copy,
    pre_delete: sink_pre_delete,
    post_delete: sink_post_delete,
    pre_new: sink_unexpected_new,
    post_new: sink_unexpected_post_new,
    update: sink_ok_progress,
    reset_timer: sink_ok,
    pause_timer: sink_ok,
    resume_timer: sink_ok,
};

unsafe extern "system" fn sink_qi(this: *mut c_void, iid: *const GUID, out: *mut *mut c_void) -> i32 {
    if iid.is_null() || out.is_null() {
        return E_POINTER;
    }
    *out = std::ptr::null_mut();
    let id = *iid;
    if !same_guid(id, IID_UNKNOWN) && !same_guid(id, IID_PROGRESS_SINK) {
        return E_NOINTERFACE;
    }
    *out = this;
    sink_add(this);
    S_OK
}

unsafe extern "system" fn sink_add(this: *mut c_void) -> u32 {
    let sink = &mut *(this as *mut Sink);
    sink.refs = sink.refs.saturating_add(1);
    sink.refs
}

unsafe extern "system" fn sink_release(this: *mut c_void) -> u32 {
    let sink = &mut *(this as *mut Sink);
    sink.refs = sink.refs.saturating_sub(1);
    let left = sink.refs;
    if left == 0 {
        let _ = Box::from_raw(this as *mut Sink);
    }
    left
}

fn same_guid(left: GUID, right: GUID) -> bool {
    left.data1 == right.data1 && left.data2 == right.data2 && left.data3 == right.data3 && left.data4 == right.data4
}

unsafe fn release_sink(sink: *mut Sink) {
    sink_release(sink.cast());
}

unsafe extern "system" fn sink_start(this: *mut c_void) -> i32 {
    let _ = this;
    S_OK
}

unsafe extern "system" fn sink_finish(this: *mut c_void, hr: i32) -> i32 {
    let state = sink_state(this);
    if hr < 0 {
        state.rejected.get_or_insert(format!("FinishOperations {hr:#x}"));
    }
    S_OK
}

unsafe extern "system" fn sink_pre_delete(this: *mut c_void, flags: u32, item: *mut c_void) -> i32 {
    let state = sink_state(this);
    state.pre_count = state.pre_count.saturating_add(1);
    state.pre_flags = flags;
    if state.pre_count != 1 {
        state.rejected = Some("回收回调出现多次 PreDeleteItem".to_string());
        return E_FAIL;
    }
    if !pickpick_rules::pre_delete_declares_recycle(flags) {
        state.rejected = Some(format!("PreDeleteItem 未声明可回收删除，标志 {flags:#x}"));
        return E_FAIL;
    }
    if item.is_null() {
        state.rejected = Some("PreDeleteItem 没有 Shell 项".to_string());
        return E_FAIL;
    }
    match display_name(item) {
        Ok(name) if normalize_path(&name) == state.expected_path => {}
        Ok(name) => {
            state.rejected = Some(format!("PreDeleteItem 的对象不是本次副本：{name}"));
            return E_FAIL;
        }
        Err(message) => {
            state.rejected = Some(message);
            return E_FAIL;
        }
    }
    // The STA call owns this handle until perform_delete returns.
    if verify_open_copy(&*state.handle, &state.expected).is_err() {
        state.rejected = Some("提交前副本身份已变化".to_string());
        return E_FAIL;
    }
    S_OK
}

unsafe extern "system" fn sink_post_delete(
    this: *mut c_void,
    _flags: u32,
    _item: *mut c_void,
    hr: i32,
    newly: *mut c_void,
) -> i32 {
    let state = sink_state(this);
    state.post_count = state.post_count.saturating_add(1);
    state.post_hr = hr;
    if state.post_count != 1 {
        state.rejected = Some("回收回调出现多次 PostDeleteItem".to_string());
        return S_OK;
    }
    if !post_delete_succeeded(hr) {
        state.rejected = Some(format!("PostDeleteItem {hr:#x}"));
        return S_OK;
    }
    if newly.is_null() {
        state.rejected = Some("PostDeleteItem 没有新的 Shell 项".to_string());
        return S_OK;
    }
    match display_name(newly) {
        Ok(name) => state.new_parsing = name,
        Err(message) => {
            state.rejected = Some(message);
            return S_OK;
        }
    }
    match owned_pidl(newly) {
        Ok(bytes) => state.new_pidl = bytes,
        Err(message) => state.rejected = Some(message),
    }
    S_OK
}

unsafe extern "system" fn sink_unexpected_rename(this: *mut c_void, _: u32, _: *mut c_void, _: *const u16) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_post_rename(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *const u16,
    _: i32,
    _: *mut c_void,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_move(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *mut c_void,
    _: *const u16,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_post_move(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *mut c_void,
    _: *const u16,
    _: i32,
    _: *mut c_void,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_copy(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *mut c_void,
    _: *const u16,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_post_copy(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *mut c_void,
    _: *const u16,
    _: i32,
    _: *mut c_void,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_new(this: *mut c_void, _: u32, _: *mut c_void, _: *const u16) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_unexpected_post_new(
    this: *mut c_void,
    _: u32,
    _: *mut c_void,
    _: *const u16,
    _: *const u16,
    _: u32,
    _: i32,
    _: *mut c_void,
) -> i32 {
    note_other(this);
    S_OK
}
unsafe extern "system" fn sink_ok_progress(this: *mut c_void, _: u32, _: u32) -> i32 {
    let _ = this;
    S_OK
}
unsafe extern "system" fn sink_ok(this: *mut c_void) -> i32 {
    let _ = this;
    S_OK
}

unsafe fn note_other(this: *mut c_void) {
    let state = sink_state(this);
    state.other_callbacks = state.other_callbacks.saturating_add(1);
    state.rejected = Some("回收过程中出现了删除以外的文件操作".to_string());
}

unsafe fn sink_state(this: *mut c_void) -> &'static mut SinkState {
    let sink = &*(this as *const Sink);
    &mut *sink.state
}

unsafe fn display_name(item: *mut c_void) -> Result<String, String> {
    let get_name = vtable_fn::<unsafe extern "system" fn(*mut c_void, i32, *mut *mut u16) -> i32>(item, 5);
    let mut name = std::ptr::null_mut();
    let hr = get_name(item, SIGDN_DESKTOPABSOLUTEPARSING, &mut name);
    if hr < 0 || name.is_null() {
        return Err(format!("无法读取 Shell 解析名 {hr:#x}"));
    }
    let text = wide_to_string(name);
    CoTaskMemFree(name.cast());
    if text.is_empty() {
        Err("Shell 解析名为空".to_string())
    } else {
        Ok(text)
    }
}

unsafe fn owned_pidl(item: *mut c_void) -> Result<Vec<u8>, String> {
    // SHGetIDListFromObject returns an owned absolute PIDL. The callback's
    // IShellItem and the individual SHITEMIDs inside that allocation are borrowed.
    struct OwnedPidl(*mut ITEMIDLIST);
    impl Drop for OwnedPidl {
        fn drop(&mut self) { unsafe { CoTaskMemFree(self.0.cast()) }; }
    }
    let mut pidl = OwnedPidl(std::ptr::null_mut());
    let hr = SHGetIDListFromObject(item, &mut pidl.0);
    if hr < 0 || pidl.0.is_null() {
        return Err(format!("无法取得回收项 PIDL {hr:#x}"));
    }
    let size = ILGetSize(pidl.0) as usize;
    if !(4..=1_048_576).contains(&size) {
        return Err("回收项 PIDL 长度无效".to_string());
    }
    let bytes = std::slice::from_raw_parts(pidl.0.cast::<u8>(), size);
    validate_pidl(bytes)?;
    Ok(bytes.to_vec())
}

fn validate_pidl(mut bytes: &[u8]) -> Result<(), String> {
    if !(4..=1_048_576).contains(&bytes.len()) {
        return Err("回收项 PIDL 为空或过长".to_string());
    }
    while bytes.len() >= 2 {
        let size = u16::from_le_bytes([bytes[0], bytes[1]]) as usize;
        if size == 0 && bytes.len() == 2 { return Ok(()); }
        if size < 2 || size > bytes.len() - 2 { break; }
        bytes = &bytes[size..];
    }
    Err("回收项 PIDL 不完整，无法核实".to_string())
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

fn shell_parsing_name(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{rest}")
    } else if let Some(rest) = path.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        path.to_string()
    }
}

unsafe fn shell_item_from_path(path: &str) -> Result<ComPtr, String> {
    let wide_path = wide(&shell_parsing_name(path));
    let mut item: *mut c_void = std::ptr::null_mut();
    let hr = SHCreateItemFromParsingName(wide_path.as_ptr(), std::ptr::null_mut(), &IID_SHELL_ITEM, &mut item);
    if hr < 0 || item.is_null() {
        return Err(format!("无法打开壳项目：{hr:#x}"));
    }
    Ok(ComPtr(item))
}

fn open_copy_handle(path: &str) -> Result<OwnedHandle, String> {
    let wide_path = wide(path);
    let handle = unsafe {
        CreateFileW(
            wide_path.as_ptr(),
            FILE_GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(format!("无法打开副本（{}）", unsafe { GetLastError() }));
    }
    Ok(OwnedHandle(handle))
}

struct Facts {
    volume: u64,
    file_id: u128,
    size: u64,
    links: u32,
    reparse: bool,
    regular: bool,
}

fn verify_open_copy(handle: &OwnedHandle, expected: &CopyExpectation) -> Result<(), String> {
    let facts = read_facts(handle).map_err(|code| format!("无法复核副本（{code}）"))?;
    if facts.reparse || !facts.regular || facts.links != 1 {
        return Err("副本不是单链接普通文件".to_string());
    }
    if facts.volume != expected.volume_serial || facts.file_id != expected.file_id || facts.size != expected.byte_size {
        return Err("副本身份或大小已变化".to_string());
    }
    let parent = parent_identity(&expected.final_path).map_err(|message| message)?;
    if parent.volume_serial != expected.parent_volume || parent.file_id != expected.parent_file_id {
        return Err("副本父目录身份已变化".to_string());
    }
    Ok(())
}

fn read_facts(handle: &OwnedHandle) -> Result<Facts, u32> {
    let basic = file_info::<FILE_BASIC_INFO>(handle, FileBasicInfo)?;
    let standard = file_info::<FILE_STANDARD_INFO>(handle, FileStandardInfo)?;
    let id = file_info::<FILE_ID_INFO>(handle, FileIdInfo)?;
    Ok(Facts {
        volume: id.VolumeSerialNumber,
        file_id: u128::from_le_bytes(id.FileId.Identifier),
        size: u64::try_from(standard.EndOfFile).unwrap_or(0),
        links: standard.NumberOfLinks,
        reparse: basic.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0,
        regular: standard.Directory == 0,
    })
}

fn parent_identity(path: &str) -> Result<FileIdentity, String> {
    let Some(parent) = Path::new(path).parent().and_then(|path| path.to_str()) else {
        return Err("副本没有父目录".to_string());
    };
    let handle = open_directory(parent)?;
    let id = file_info::<FILE_ID_INFO>(&handle, FileIdInfo).map_err(|code| format!("无法读取父目录身份（{code}）"))?;
    Ok(FileIdentity::from_bytes(id.VolumeSerialNumber, &id.FileId.Identifier))
}

fn open_directory(path: &str) -> Result<OwnedHandle, String> {
    let wide_path = wide(path);
    let handle = unsafe {
        CreateFileW(
            wide_path.as_ptr(),
            FILE_GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | 0x0200_0000,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        Err(format!("无法打开目录（{}）", unsafe { GetLastError() }))
    } else {
        Ok(OwnedHandle(handle))
    }
}

fn file_info<T>(handle: &OwnedHandle, class: i32) -> Result<T, u32> {
    let mut info = unsafe { std::mem::zeroed() };
    let ok = unsafe {
        GetFileInformationByHandleEx(handle.0, class, &mut info as *mut T as *mut _, std::mem::size_of::<T>() as u32)
    };
    if ok == 0 {
        Err(unsafe { GetLastError() })
    } else {
        Ok(info)
    }
}

fn hash_handle(handle: &OwnedHandle) -> Result<[u8; 32], u32> {
    unsafe {
        SetFilePointerEx(handle.0, 0, std::ptr::null_mut(), FILE_BEGIN);
    }
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1024 * 1024];
    loop {
        let mut read = 0u32;
        let ok = unsafe { ReadFile(handle.0, buffer.as_mut_ptr(), buffer.len() as u32, &mut read, std::ptr::null_mut()) };
        if ok == 0 {
            return Err(unsafe { GetLastError() });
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

fn path_exists(path: &str) -> bool {
    let wide_path = wide(path);
    let attrs = unsafe { windows_sys::Win32::Storage::FileSystem::GetFileAttributesW(wide_path.as_ptr()) };
    attrs != windows_sys::Win32::Storage::FileSystem::INVALID_FILE_ATTRIBUTES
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

fn wide(text: &str) -> Vec<u16> {
    Path::new(text).as_os_str().encode_wide().chain(std::iter::once(0)).collect()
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

    #[test]
    fn direct_path_recycle_and_bin_restore_are_refused() {
        let effect = shell_recycle_move(&TrashMove {
            path: r"C:\album\a.JPG",
            relative_name: "a.JPG",
            photo_id: "p",
        });
        assert!(matches!(effect, TrashMoveEffect::Failed(message) if message.contains("拒绝直接回收")));
        let status = shell_restore_recorded("a.JPG", r"C:\album\a.JPG", Some("::{bin}"));
        assert!(matches!(status, TrashRestoreFileStatus::Failed { message } if message.contains("保护目录")));
        assert!(recycle_operation_flags_valid(shell_delete_flags()));
        assert_eq!(shell_delete_flags() & pickpick_rules::FOFX_RECYCLEONDELETE, pickpick_rules::FOFX_RECYCLEONDELETE);
        assert_eq!(shell_delete_flags() & pickpick_rules::FOF_RENAMEONCOLLISION, 0);
        assert_eq!(shell_delete_flags() & pickpick_rules::FOF_WANTNUKEWARNING, 0);
    }
}
