// version: 1.1
// author: wilbur
// decription: 明确回收标志与回调完整性

//! 回收站预检的纯规则。不调用 `IFileOperation`。
//!
//! 明确回收标志是 `FOFX_RECYCLEONDELETE`（0x00080000）。只带 `FOF_ALLOWUNDO`
//! 不能证明系统一定会进回收站。`FOF_RENAMEONCOLLISION` 与 `FOF_WANTNUKEWARNING`
//! 不允许出现。回调必须声明 `TSF_DELETE_RECYCLE_IF_POSSIBLE`，且新旧项各出现一次。

pub const FOF_SILENT: u32 = 0x0004;
pub const FOF_RENAMEONCOLLISION: u32 = 0x0008;
pub const FOF_NOCONFIRMATION: u32 = 0x0010;
pub const FOF_ALLOWUNDO: u32 = 0x0040;
pub const FOF_FILESONLY: u32 = 0x0080;
pub const FOF_NOERRORUI: u32 = 0x0400;
pub const FOF_NORECURSION: u32 = 0x1000;
pub const FOF_WANTNUKEWARNING: u32 = 0x4000;
pub const FOFX_RECYCLEONDELETE: u32 = 0x0008_0000;
pub const FOFX_EARLYFAILURE: u32 = 0x0010_0000;
pub const TSF_DELETE_RECYCLE_IF_POSSIBLE: u32 = 0x80;
/// 删除文件时 `PostDeleteItem` 的成功码，表示该项没有子项。不是失败，也不表示永久删除。
pub const COPYENGINE_S_DONT_PROCESS_CHILDREN: i32 = 0x0027_0008;

pub fn post_delete_succeeded(hr: i32) -> bool {
    hr == 0 || hr == COPYENGINE_S_DONT_PROCESS_CHILDREN
}

pub const RECYCLE_DELETE_FLAGS: u32 = FOFX_RECYCLEONDELETE
    | FOF_ALLOWUNDO
    | FOF_NOCONFIRMATION
    | FOF_SILENT
    | FOF_NOERRORUI
    | FOFX_EARLYFAILURE
    | FOF_FILESONLY
    | FOF_NORECURSION;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HardLinkAmbiguity {
    pub index: usize,
    pub number_of_links: u32,
}

pub fn recycle_operation_flags_valid(flags: u32) -> bool {
    flags & FOFX_RECYCLEONDELETE != 0
        && flags & FOF_NOCONFIRMATION != 0
        && flags & FOF_RENAMEONCOLLISION == 0
        && flags & FOF_WANTNUKEWARNING == 0
}

pub fn pre_delete_declares_recycle(flags: u32) -> bool {
    flags & TSF_DELETE_RECYCLE_IF_POSSIBLE != 0
}

/// 没有新回收对象、回调缺失、HRESULT 不是 S_OK 或操作被中止时，都不能算成功。
pub fn sink_observation_acceptable(
    pre_count: u32,
    post_count: u32,
    pre_flags: u32,
    post_hr: i32,
    new_item: bool,
    aborted: bool,
) -> Result<(), &'static str> {
    if pre_count != 1 || post_count != 1 {
        return Err("回收回调不是恰好一次 Pre 和一次 Post");
    }
    if !pre_delete_declares_recycle(pre_flags) {
        return Err("PreDeleteItem 未声明可回收删除");
    }
    if !post_delete_succeeded(post_hr) {
        return Err("PostDeleteItem 不是成功");
    }
    if !new_item {
        return Err("PostDeleteItem 没有新的 Shell 项");
    }
    if aborted {
        return Err("回收操作已中止");
    }
    Ok(())
}

/// `NumberOfLinks > 1` 时整批拒绝。返回第一个硬链接的位置，调用方不得移动任何文件。
pub fn preflight_link_counts(link_counts: &[u32]) -> Result<(), HardLinkAmbiguity> {
    for (index, number_of_links) in link_counts.iter().copied().enumerate() {
        if number_of_links > 1 {
            return Err(HardLinkAmbiguity {
                index,
                number_of_links,
            });
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_recycle_flag_is_required_and_hard_links_reject_the_batch() {
        assert_eq!(FOFX_RECYCLEONDELETE, 0x0008_0000);
        assert_eq!(TSF_DELETE_RECYCLE_IF_POSSIBLE, 0x80);
        assert!(recycle_operation_flags_valid(RECYCLE_DELETE_FLAGS));
        assert!(!recycle_operation_flags_valid(FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT));
        assert!(!recycle_operation_flags_valid(RECYCLE_DELETE_FLAGS | FOF_RENAMEONCOLLISION));
        assert!(!recycle_operation_flags_valid(RECYCLE_DELETE_FLAGS | FOF_WANTNUKEWARNING));
        assert!(pre_delete_declares_recycle(TSF_DELETE_RECYCLE_IF_POSSIBLE));
        assert!(!pre_delete_declares_recycle(0));
        assert!(sink_observation_acceptable(1, 1, TSF_DELETE_RECYCLE_IF_POSSIBLE, 0, true, false).is_ok());
        assert!(sink_observation_acceptable(0, 1, TSF_DELETE_RECYCLE_IF_POSSIBLE, 0, true, false).is_err());
        assert!(sink_observation_acceptable(1, 1, 0, 0, true, false).is_err());
        assert!(sink_observation_acceptable(1, 1, TSF_DELETE_RECYCLE_IF_POSSIBLE, 0, false, false).is_err());
        assert!(sink_observation_acceptable(1, 1, TSF_DELETE_RECYCLE_IF_POSSIBLE, 0, true, true).is_err());
        assert!(preflight_link_counts(&[1, 1, 1]).is_ok());
        assert_eq!(
            preflight_link_counts(&[1, 2, 1]).unwrap_err(),
            HardLinkAmbiguity {
                index: 1,
                number_of_links: 2,
            }
        );
    }
}
