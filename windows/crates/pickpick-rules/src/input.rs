// version: 1.0
// author: wilbur
// decription: 逻辑键到选片动作的映射

//! 逻辑键到动作。不读取操作系统事件。
//!
//! Windows 上 Ctrl 代替 Mac 的 Command。Alt 相当于 Option，直接拦住快捷键。
//! Delete 与 Backspace 是同一个动作：相似组里把两张都标成待删除，不表示立刻删文件。
//! 缓冲页的 Tab 和功能键不返回，与 `inputRouter.swift` 一致；`?` 即使带着 Shift 也是普通键。

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    Home,
    Preview,
    Groups,
    Review,
    Buffer,
    Analysis,
    Failure,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DialogKind {
    Template,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Modifiers {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
}

impl Modifiers {
    pub const NONE: Self = Self {
        ctrl: false,
        alt: false,
        shift: false,
    };
    pub const CTRL: Self = Self {
        ctrl: true,
        alt: false,
        shift: false,
    };
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LogicalKey {
    Escape,
    Tab,
    Enter,
    Space,
    Backspace,
    /// Windows 键盘上的 Delete。映射结果与 Backspace 相同。
    Delete,
    Left,
    Right,
    Up,
    Down,
    Char(char),
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReviewKeyDecision {
    Delete,
    LikeAndKeep,
    Keep,
    KeepLeft,
    KeepRight,
    KeepBoth,
    /// 只标记两张待删除，确认回收站之前不碰磁盘。
    DeleteBoth,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputAction {
    OpenFolder,
    Undo,
    Back,
    Help,
    Cancel,
    DismissDialog,
    ZoomIn,
    ZoomOut,
    Fit,
    MovePhoto { delta: i32 },
    ToggleLike,
    Decide(ReviewKeyDecision),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InputContext {
    pub route: Route,
    pub dialog: Option<DialogKind>,
    pub comparing: bool,
    pub can_undo: bool,
    pub has_progress: bool,
}

impl InputContext {
    pub fn bare(route: Route) -> Self {
        Self {
            route,
            dialog: None,
            comparing: false,
            can_undo: false,
            has_progress: false,
        }
    }
}

pub fn map_key(
    context: &InputContext,
    key: LogicalKey,
    modifiers: Modifiers,
    is_repeat: bool,
) -> Option<InputAction> {
    let action = action_for(context, key, modifiers)?;
    if is_repeat && !is_repeatable(action) {
        return None;
    }
    Some(action)
}

pub fn map_blank_click(context: &InputContext) -> Option<InputAction> {
    if context.dialog.is_some() {
        return None;
    }
    if context.route == Route::Buffer {
        Some(InputAction::Back)
    } else {
        None
    }
}

fn is_repeatable(action: InputAction) -> bool {
    matches!(
        action,
        InputAction::MovePhoto { .. } | InputAction::ZoomIn | InputAction::ZoomOut
    )
}

fn action_for(context: &InputContext, key: LogicalKey, modifiers: Modifiers) -> Option<InputAction> {
    if modifiers.alt {
        return None;
    }
    let key = normalize(key);

    if context.dialog.is_some() {
        if modifiers.ctrl {
            return None;
        }
        return match key {
            LogicalKey::Escape => Some(InputAction::DismissDialog),
            _ => None,
        };
    }

    if modifiers.ctrl {
        if modifiers.shift {
            return None;
        }
        return match key {
            LogicalKey::Char('z') if matches!(context.route, Route::Review | Route::Buffer) => {
                if context.can_undo && !blocked_by_progress(context) {
                    Some(InputAction::Undo)
                } else {
                    None
                }
            }
            LogicalKey::Char('o') if allows_open_folder(context) => Some(InputAction::OpenFolder),
            _ => None,
        };
    }

    if context.route == Route::Buffer {
        return match key {
            LogicalKey::Tab | LogicalKey::Other => None,
            _ => Some(InputAction::Back),
        };
    }

    if key == LogicalKey::Escape {
        return if context.route == Route::Analysis || context.has_progress {
            Some(InputAction::Cancel)
        } else {
            Some(InputAction::Back)
        };
    }
    if key == LogicalKey::Char('?') {
        return Some(InputAction::Help);
    }
    if !matches!(context.route, Route::Preview | Route::Review) {
        return None;
    }

    match key {
        LogicalKey::Char('+') | LogicalKey::Char('=') => return Some(InputAction::ZoomIn),
        LogicalKey::Char('-') => return Some(InputAction::ZoomOut),
        LogicalKey::Char('r') => return Some(InputAction::Fit),
        _ => {}
    }

    if context.route == Route::Preview {
        return match key {
            LogicalKey::Left => Some(InputAction::MovePhoto { delta: -1 }),
            LogicalKey::Right => Some(InputAction::MovePhoto { delta: 1 }),
            LogicalKey::Space => Some(InputAction::ToggleLike),
            _ => None,
        };
    }

    if context.comparing {
        return match key {
            LogicalKey::Left => Some(InputAction::Decide(ReviewKeyDecision::KeepLeft)),
            LogicalKey::Right => Some(InputAction::Decide(ReviewKeyDecision::KeepRight)),
            LogicalKey::Space => Some(InputAction::Decide(ReviewKeyDecision::KeepBoth)),
            LogicalKey::Backspace => Some(InputAction::Decide(ReviewKeyDecision::DeleteBoth)),
            _ => None,
        };
    }

    match key {
        LogicalKey::Left | LogicalKey::Char('a') => Some(InputAction::Decide(ReviewKeyDecision::Delete)),
        LogicalKey::Right | LogicalKey::Char('d') => Some(InputAction::Decide(ReviewKeyDecision::Keep)),
        LogicalKey::Space => Some(InputAction::Decide(ReviewKeyDecision::LikeAndKeep)),
        _ => None,
    }
}

fn normalize(key: LogicalKey) -> LogicalKey {
    match key {
        LogicalKey::Delete => LogicalKey::Backspace,
        LogicalKey::Char(ch) => LogicalKey::Char(ch.to_ascii_lowercase()),
        other => other,
    }
}

fn allows_open_folder(context: &InputContext) -> bool {
    if context.dialog.is_some() || context.has_progress {
        return false;
    }
    matches!(
        context.route,
        Route::Home | Route::Preview | Route::Groups | Route::Review
    )
}

fn blocked_by_progress(context: &InputContext) -> bool {
    context.has_progress && context.route != Route::Analysis
}

#[cfg(test)]
mod tests {
    use super::*;

    fn review(comparing: bool, can_undo: bool) -> InputContext {
        InputContext {
            route: Route::Review,
            dialog: None,
            comparing,
            can_undo,
            has_progress: false,
        }
    }

    #[test]
    fn windows_shortcuts_mark_both_without_deleting_files() {
        let similar = review(true, true);
        assert_eq!(
            map_key(&similar, LogicalKey::Char('o'), Modifiers::CTRL, false),
            Some(InputAction::OpenFolder)
        );
        assert_eq!(
            map_key(&similar, LogicalKey::Char('z'), Modifiers::CTRL, false),
            Some(InputAction::Undo)
        );
        assert_eq!(
            map_key(&InputContext::bare(Route::Home), LogicalKey::Char('O'), Modifiers::CTRL, false),
            Some(InputAction::OpenFolder)
        );
        for key in [LogicalKey::Backspace, LogicalKey::Delete] {
            assert_eq!(
                map_key(&similar, key, Modifiers::NONE, false),
                Some(InputAction::Decide(ReviewKeyDecision::DeleteBoth))
            );
        }
        let normal = review(false, true);
        assert_eq!(map_key(&normal, LogicalKey::Backspace, Modifiers::NONE, false), None);
        assert_eq!(map_key(&normal, LogicalKey::Delete, Modifiers::NONE, false), None);
        assert_eq!(
            map_key(&normal, LogicalKey::Left, Modifiers::NONE, false),
            Some(InputAction::Decide(ReviewKeyDecision::Delete))
        );
    }

    #[test]
    fn buffer_page_returns_for_plain_keys_only() {
        let mut with_history = InputContext::bare(Route::Buffer);
        with_history.can_undo = true;
        let mut no_history = InputContext::bare(Route::Buffer);
        no_history.can_undo = false;
        let shift = Modifiers {
            ctrl: false,
            alt: false,
            shift: true,
        };
        let ctrl_shift = Modifiers {
            ctrl: true,
            alt: false,
            shift: true,
        };
        let alt = Modifiers {
            ctrl: false,
            alt: true,
            shift: false,
        };

        assert_eq!(
            map_key(&with_history, LogicalKey::Char('o'), Modifiers::CTRL, false),
            None
        );
        assert_eq!(
            map_key(&with_history, LogicalKey::Char('?'), shift, false),
            Some(InputAction::Back)
        );
        assert_eq!(
            map_key(&with_history, LogicalKey::Char('z'), Modifiers::CTRL, false),
            Some(InputAction::Undo)
        );
        assert_eq!(map_key(&no_history, LogicalKey::Char('z'), Modifiers::CTRL, false), None);
        assert_eq!(
            map_key(&with_history, LogicalKey::Escape, Modifiers::NONE, false),
            Some(InputAction::Back)
        );
        assert_eq!(map_blank_click(&with_history), Some(InputAction::Back));
        assert_eq!(
            map_key(&with_history, LogicalKey::Char('a'), Modifiers::NONE, false),
            Some(InputAction::Back)
        );
        assert_eq!(
            map_key(&with_history, LogicalKey::Backspace, Modifiers::NONE, false),
            Some(InputAction::Back)
        );
        assert_eq!(map_key(&with_history, LogicalKey::Tab, Modifiers::NONE, false), None);
        assert_eq!(map_key(&with_history, LogicalKey::Other, Modifiers::NONE, false), None);
        assert_eq!(map_key(&with_history, LogicalKey::Char('a'), Modifiers::CTRL, false), None);
        assert_eq!(map_key(&with_history, LogicalKey::Char('o'), ctrl_shift, false), None);
        assert_eq!(map_key(&with_history, LogicalKey::Char('z'), ctrl_shift, false), None);
        assert_eq!(map_key(&with_history, LogicalKey::Char('o'), alt, false), None);
        assert_eq!(map_blank_click(&InputContext::bare(Route::Review)), None);
    }

    #[test]
    fn decision_keys_do_not_repeat_preview_paging_and_zoom_do() {
        let similar = review(true, false);
        assert_eq!(
            map_key(&similar, LogicalKey::Left, Modifiers::NONE, false),
            Some(InputAction::Decide(ReviewKeyDecision::KeepLeft))
        );
        assert_eq!(map_key(&similar, LogicalKey::Left, Modifiers::NONE, true), None);
        assert_eq!(map_key(&similar, LogicalKey::Space, Modifiers::NONE, true), None);
        assert_eq!(map_key(&similar, LogicalKey::Delete, Modifiers::NONE, true), None);

        let preview = InputContext::bare(Route::Preview);
        assert_eq!(
            map_key(&preview, LogicalKey::Right, Modifiers::NONE, true),
            Some(InputAction::MovePhoto { delta: 1 })
        );
        assert_eq!(
            map_key(&preview, LogicalKey::Left, Modifiers::NONE, true),
            Some(InputAction::MovePhoto { delta: -1 })
        );
        assert_eq!(
            map_key(&preview, LogicalKey::Char('+'), Modifiers::NONE, true),
            Some(InputAction::ZoomIn)
        );
        assert_eq!(
            map_key(&preview, LogicalKey::Char('-'), Modifiers::NONE, false),
            Some(InputAction::ZoomOut)
        );
        assert_eq!(map_key(&preview, LogicalKey::Space, Modifiers::NONE, true), None);
        assert_eq!(
            map_key(&preview, LogicalKey::Space, Modifiers::NONE, false),
            Some(InputAction::ToggleLike)
        );
    }
}
