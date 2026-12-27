// version: 1.0
// author: wilbur
// decription: 回收站标志与硬链接预检

//! 回收站预检的纯规则。不调用 `IFileOperation`。
//!
//! 标志值来自 `shellapi.h`：`FOF_SILENT` 0x0004，`FOF_NOCONFIRMATION` 0x0010，
//! `FOF_ALLOWUNDO` 0x0040。缺了 `FOF_ALLOWUNDO` 会变成永久删除，整组标志不合法。

pub const FOF_SILENT: u32 = 0x0004;
pub const FOF_NOCONFIRMATION: u32 = 0x0010;
pub const FOF_ALLOWUNDO: u32 = 0x0040;

pub const RECYCLE_DELETE_FLAGS: u32 = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HardLinkAmbiguity {
    pub index: usize,
    pub number_of_links: u32,
}

pub fn recycle_operation_flags_valid(flags: u32) -> bool {
    flags & FOF_ALLOWUNDO != 0 && flags & FOF_NOCONFIRMATION != 0 && flags & FOF_SILENT != 0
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
    fn missing_allowundo_is_illegal_and_hard_links_reject_the_batch() {
        assert_eq!(FOF_ALLOWUNDO, 0x0040);
        assert_eq!(FOF_NOCONFIRMATION, 0x0010);
        assert_eq!(FOF_SILENT, 0x0004);
        assert!(recycle_operation_flags_valid(RECYCLE_DELETE_FLAGS));
        assert_eq!(
            RECYCLE_DELETE_FLAGS & (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT),
            RECYCLE_DELETE_FLAGS
        );

        let missing_undo = RECYCLE_DELETE_FLAGS & !FOF_ALLOWUNDO;
        assert_eq!(missing_undo & FOF_NOCONFIRMATION, FOF_NOCONFIRMATION);
        assert_eq!(missing_undo & FOF_SILENT, FOF_SILENT);
        assert!(!recycle_operation_flags_valid(missing_undo));
        assert!(!recycle_operation_flags_valid(FOF_ALLOWUNDO));
        assert!(!recycle_operation_flags_valid(0));

        assert!(preflight_link_counts(&[1, 1, 1]).is_ok());
        assert_eq!(
            preflight_link_counts(&[1, 2, 1]).unwrap_err(),
            HardLinkAmbiguity {
                index: 1,
                number_of_links: 2,
            }
        );
        assert!(preflight_link_counts(&[3]).is_err());
    }
}
