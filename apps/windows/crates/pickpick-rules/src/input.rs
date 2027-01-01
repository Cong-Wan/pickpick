// version: 1.1
// author: wilbur
// decription: 选片动作与分析历史等弹窗的按键映射

//! 逻辑键到动作。不读取操作系统事件。
//!
//! Windows 上 Ctrl 代替 Mac 的 Command。Alt 相当于 Option，直接拦住快捷键。
//! Delete 与 Backspace 是同一个动作：相似组里把两张都标成待删除，不表示立刻删文件。
//! 缓冲页的 Tab 和功能键不返回，与 `inputRouter.swift` 一致；`?` 即使带着 Shift 也是普通键。
//!
//! 按下时记下路由、弹窗、图库、组、队首。松开时这五项还相同，才提交一次。
//! 决策键长按不连发。预览翻页和缩放仍可重复。触控板相位机先不做。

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

/// 弹窗对齐 `appDialog`。废纸篓是清单、确认、执行、结果四个阶段。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DialogKind {
    Mode {
        cancel_on_escape: bool,
        identity: String,
    },
    Shortcuts,
    Template {
        left: String,
        right: String,
    },
    TrashManifest {
        manifest_id: String,
        operation_id: String,
    },
    TrashConfirm {
        manifest_id: String,
        operation_id: String,
    },
    TrashExecuting {
        manifest_id: String,
        operation_id: String,
    },
    TrashResult {
        manifest_id: String,
        operation_id: String,
    },
    Recovery,
    History,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TemplateSide {
    Left,
    Right,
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
    ChooseTemplate(TemplateSide),
    TrashBackToManifest,
    TrashDismissResult,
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

    if let Some(dialog) = &context.dialog {
        if modifiers.ctrl {
            return None;
        }
        return dialog_action(dialog, key);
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

fn dialog_action(dialog: &DialogKind, key: LogicalKey) -> Option<InputAction> {
    match dialog {
        DialogKind::Template { .. } => match key {
            LogicalKey::Left => Some(InputAction::ChooseTemplate(TemplateSide::Left)),
            LogicalKey::Right => Some(InputAction::ChooseTemplate(TemplateSide::Right)),
            LogicalKey::Escape => Some(InputAction::DismissDialog),
            _ => None,
        },
        DialogKind::TrashManifest { .. } => {
            if key == LogicalKey::Escape {
                Some(InputAction::DismissDialog)
            } else {
                None
            }
        }
        DialogKind::TrashConfirm { .. } => {
            if key == LogicalKey::Escape {
                Some(InputAction::TrashBackToManifest)
            } else {
                None
            }
        }
        DialogKind::TrashResult { .. } => {
            if key == LogicalKey::Escape {
                Some(InputAction::TrashDismissResult)
            } else {
                None
            }
        }
        DialogKind::TrashExecuting { .. } => None,
        DialogKind::Recovery | DialogKind::History => {
            if key == LogicalKey::Escape {
                Some(InputAction::DismissDialog)
            } else {
                None
            }
        }
        DialogKind::Mode { cancel_on_escape, .. } => {
            if key != LogicalKey::Escape {
                return None;
            }
            if *cancel_on_escape {
                Some(InputAction::Cancel)
            } else {
                Some(InputAction::DismissDialog)
            }
        }
        DialogKind::Shortcuts => {
            if key == LogicalKey::Escape {
                Some(InputAction::DismissDialog)
            } else {
                None
            }
        }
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

/// 按下时记下的上下文。图库身份含 `library_id` 和 `revision`，
/// 因为同一路径再次导入也是新会话。队首是待选前两张，对齐 `headIds`。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PressContext {
    pub route: Route,
    pub dialog: Option<DialogKind>,
    pub library_id: Option<String>,
    pub revision: Option<String>,
    pub group_id: Option<String>,
    pub head_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PressCommit {
    recorded: Option<PressContext>,
    pending: Option<InputAction>,
    committed: bool,
}

impl Default for PressCommit {
    fn default() -> Self {
        Self {
            recorded: None,
            pending: None,
            committed: false,
        }
    }
}

impl PressCommit {
    pub fn begin(&mut self, context: PressContext) {
        self.recorded = Some(context);
        self.pending = None;
        self.committed = false;
    }

    /// 松开时上下文必须还是按下时那一套，并且这一下还没提交过。
    pub fn end(&mut self, context: &PressContext, action: InputAction) -> Option<InputAction> {
        let Some(recorded) = &self.recorded else {
            return None;
        };
        if recorded != context {
            self.clear();
            return None;
        }
        if self.committed {
            return None;
        }
        self.committed = true;
        Some(action)
    }

    /// 双击的第二下不重新记录。保持已提交，后面的松开不再提交。
    pub fn note_extra_click(&mut self) {
        self.committed = true;
    }

    /// 可重复的翻页和缩放在按下时就提交。决策动作只记录，等松开。
    pub fn key_down(&mut self, context: PressContext, action: InputAction) -> Option<InputAction> {
        self.recorded = Some(context);
        self.pending = Some(action);
        if is_repeatable(action) {
            self.committed = true;
            Some(action)
        } else {
            self.committed = false;
            None
        }
    }

    pub fn key_repeat(&mut self, context: &PressContext) -> Option<InputAction> {
        let recorded = self.recorded.as_ref()?;
        if recorded != context {
            return None;
        }
        let action = self.pending?;
        if is_repeatable(action) {
            Some(action)
        } else {
            None
        }
    }

    pub fn key_up(&mut self, context: &PressContext) -> Option<InputAction> {
        let action = self.pending.take()?;
        let recorded = self.recorded.take()?;
        if self.committed || recorded != *context {
            return None;
        }
        self.committed = true;
        Some(action)
    }

    pub fn cancel(&mut self) {
        self.clear();
    }

    fn clear(&mut self) {
        self.recorded = None;
        self.pending = None;
        self.committed = false;
    }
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

    fn press_context() -> PressContext {
        PressContext {
            route: Route::Review,
            dialog: None,
            library_id: Some("lib".to_string()),
            revision: Some("rev-1".to_string()),
            group_id: Some("similar-0618".to_string()),
            head_ids: vec!["4138".to_string(), "4139".to_string()],
        }
    }

    #[test]
    fn release_submits_once_only_when_press_context_matches() {
        let context = press_context();
        let action = InputAction::Decide(ReviewKeyDecision::KeepLeft);
        let mut press = PressCommit::default();
        assert!(press.key_down(context.clone(), action).is_none());
        assert!(press.key_repeat(&context).is_none());
        assert_eq!(press.key_up(&context), Some(action));
        assert!(press.key_up(&context).is_none());

        let mut moved = context.clone();
        moved.head_ids[0] = "4140".to_string();
        press.key_down(context.clone(), action);
        assert!(press.key_up(&moved).is_none());

        let mut other_library = context.clone();
        other_library.revision = Some("rev-2".to_string());
        press.key_down(context.clone(), action);
        assert!(press.key_up(&other_library).is_none());

        let mut other_route = context.clone();
        other_route.route = Route::Preview;
        press.key_down(context.clone(), action);
        assert!(press.key_up(&other_route).is_none());

        let mut dialog = context.clone();
        dialog.dialog = Some(DialogKind::TrashManifest {
            manifest_id: "m1".to_string(),
            operation_id: "op1".to_string(),
        });
        press.begin(context.clone());
        assert_eq!(press.end(&dialog, action), None);

        press.begin(context.clone());
        assert_eq!(press.end(&context, action), Some(action));
        assert_eq!(press.end(&context, action), None);
        press.begin(context.clone());
        press.note_extra_click();
        assert!(press.end(&context, action).is_none());

        let paging = InputAction::MovePhoto { delta: 1 };
        let preview = PressContext {
            route: Route::Preview,
            ..context
        };
        assert_eq!(press.key_down(preview.clone(), paging), Some(paging));
        assert_eq!(press.key_repeat(&preview), Some(paging));
        assert!(press.key_up(&preview).is_none());
    }

    #[test]
    fn trash_dialogs_and_template_follow_the_current_router() {
        let mut manifest = InputContext::bare(Route::Groups);
        manifest.dialog = Some(DialogKind::TrashManifest {
            manifest_id: "m".to_string(),
            operation_id: "o".to_string(),
        });
        let mut confirm = InputContext::bare(Route::Groups);
        confirm.dialog = Some(DialogKind::TrashConfirm {
            manifest_id: "m".to_string(),
            operation_id: "o".to_string(),
        });
        let mut executing = InputContext::bare(Route::Groups);
        executing.dialog = Some(DialogKind::TrashExecuting {
            manifest_id: "m".to_string(),
            operation_id: "o".to_string(),
        });
        let mut result = InputContext::bare(Route::Groups);
        result.dialog = Some(DialogKind::TrashResult {
            manifest_id: "m".to_string(),
            operation_id: "o".to_string(),
        });
        let mut template = InputContext::bare(Route::Review);
        template.dialog = Some(DialogKind::Template {
            left: "4138".to_string(),
            right: "4139".to_string(),
        });
        let mut busy_mode = InputContext::bare(Route::Home);
        busy_mode.dialog = Some(DialogKind::Mode {
            cancel_on_escape: true,
            identity: "import".to_string(),
        });

        assert_eq!(
            map_key(&manifest, LogicalKey::Escape, Modifiers::NONE, false),
            Some(InputAction::DismissDialog)
        );
        assert_eq!(
            map_key(&confirm, LogicalKey::Escape, Modifiers::NONE, false),
            Some(InputAction::TrashBackToManifest)
        );
        assert_eq!(map_key(&executing, LogicalKey::Escape, Modifiers::NONE, false), None);
        assert_eq!(
            map_key(&result, LogicalKey::Escape, Modifiers::NONE, false),
            Some(InputAction::TrashDismissResult)
        );
        assert_eq!(
            map_key(&template, LogicalKey::Left, Modifiers::NONE, false),
            Some(InputAction::ChooseTemplate(TemplateSide::Left))
        );
        assert_eq!(
            map_key(&template, LogicalKey::Right, Modifiers::NONE, false),
            Some(InputAction::ChooseTemplate(TemplateSide::Right))
        );
        assert_eq!(
            map_key(&busy_mode, LogicalKey::Escape, Modifiers::NONE, false),
            Some(InputAction::Cancel)
        );
        assert_eq!(map_key(&template, LogicalKey::Escape, Modifiers::CTRL, false), None);
    }
}
