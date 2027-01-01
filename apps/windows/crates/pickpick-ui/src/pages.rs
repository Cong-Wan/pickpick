// version: 1.1
// author: wilbur
// decription: 七类页面与分析历史、原件恢复等弹窗

//! 首页、打开方式、分析、预览、日期分组、挑选、待删除清单分开保留。
//! 挑选里面再分单图、双图、模板、缓冲和快捷键，但它们不是第八类主导航。

use pickpick_core::{AppDialog, AppRoute, GroupKind, ModeContext};

use crate::session::{Shell, TrashPhase};

pub const CATALOG: [&str; 7] = ["首页", "打开方式", "分析", "预览", "日期分组", "挑选", "待删除清单"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PickPart {
    Single,
    Compare,
    Template,
    Buffer,
    Shortcuts,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Surface {
    Home,
    OpenMode,
    Analysis,
    Preview,
    DateGroups,
    Pick(PickPart),
    Trash(TrashPhase),
    Recovery,
    History,
}

pub fn visible(shell: &Shell) -> Vec<Surface> {
    let mut pages = Vec::new();
    if shell.route != AppRoute::Home || shell.dialog.is_none() {
        pages.push(base_surface(shell));
    } else {
        pages.push(Surface::Home);
    }
    if let Some(extra) = overlay(shell) {
        if pages.last() != Some(&extra) {
            pages.push(extra);
        }
    }
    pages
}

fn base_surface(shell: &Shell) -> Surface {
    match shell.route {
        AppRoute::Home => Surface::Home,
        AppRoute::Analysis => Surface::Analysis,
        AppRoute::Failure => Surface::Analysis,
        AppRoute::Preview => Surface::Preview,
        AppRoute::Groups => Surface::DateGroups,
        AppRoute::Review => Surface::Pick(if shell.is_comparing() {
            PickPart::Compare
        } else {
            PickPart::Single
        }),
        AppRoute::Buffer => Surface::Pick(PickPart::Buffer),
    }
}

fn overlay(shell: &Shell) -> Option<Surface> {
    match &shell.dialog {
        Some(AppDialog::Mode(ModeContext::Candidate { .. } | ModeContext::Current { .. })) => Some(Surface::OpenMode),
        Some(AppDialog::Shortcuts) => Some(Surface::Pick(PickPart::Shortcuts)),
        Some(AppDialog::Template { .. }) => Some(Surface::Pick(PickPart::Template)),
        Some(AppDialog::TrashManifest { .. }) => Some(Surface::Trash(TrashPhase::Manifest)),
        Some(AppDialog::TrashConfirm { .. }) => Some(Surface::Trash(TrashPhase::Confirm)),
        Some(AppDialog::TrashExecuting { .. }) => Some(Surface::Trash(TrashPhase::Executing)),
        Some(AppDialog::TrashResult { .. }) => Some(Surface::Trash(TrashPhase::Result)),
        Some(AppDialog::Recovery) => Some(Surface::Recovery),
        Some(AppDialog::History) => Some(Surface::History),
        None => None,
    }
}

pub fn catalog_names() -> &'static [&'static str] {
    &CATALOG
}

pub fn is_pick(surface: Surface) -> bool {
    matches!(surface, Surface::Pick(_))
}

pub fn group_kind_label(kind: GroupKind) -> &'static str {
    match kind {
        GroupKind::Normal => crate::copy::NORMAL_PHOTOS,
        GroupKind::Similar => crate::copy::SIMILAR_PHOTOS,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::{ControlId, Shell};

    #[test]
    fn seven_pages_stay_separate() {
        assert_eq!(CATALOG.len(), 7);
        assert_eq!(CATALOG[0], "首页");
        assert_eq!(CATALOG[6], "待删除清单");
        let mut shell = Shell::new();
        assert_eq!(visible(&shell), vec![Surface::Home]);
        shell.on_control(ControlId::Sample("coastWalk".to_string()), 0);
        let pages = visible(&shell);
        assert_eq!(pages, vec![Surface::Home, Surface::OpenMode]);
        assert!(pages.iter().any(|page| *page == Surface::OpenMode));
        assert!(!pages.iter().any(|page| matches!(page, Surface::Pick(_))));
        shell.on_control(ControlId::ChoosePick, 1000);
        assert_eq!(visible(&shell), vec![Surface::DateGroups]);
        assert!(is_pick(Surface::Pick(PickPart::Single)));
        assert!(!is_pick(Surface::Home));
        assert_eq!(group_kind_label(pickpick_core::GroupKind::Normal), "正常照片");
        shell.on_control(ControlId::Help, 2000);
        assert_eq!(
            visible(&shell),
            vec![Surface::DateGroups, Surface::Pick(PickPart::Shortcuts)]
        );
    }
}
