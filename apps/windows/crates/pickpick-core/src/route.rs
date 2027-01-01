// version: 1.1
// author: wilbur
// decription: 页面路由、分析历史与文件操作弹窗、会话标识核对

//! 路由对齐 `appRoute.swift`。废纸篓弹窗是四个阶段：清单、确认、执行、结果。
//!
//! 后台回调必须同时对上 `import_id`、`request_id`、`library_id`、`revision`。
//! 关弹窗还要对上 `dialog_id`。旧标识不能关掉新弹窗，也不能覆盖新会话的画布。

use crate::ids::SessionId;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AppRoute {
    Home,
    Preview,
    Groups,
    Review,
    Buffer,
    Analysis,
    Failure,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LibraryMode {
    Preview,
    Pick,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ModeContext {
    Candidate {
        import_id: SessionId,
    },
    Current {
        library_id: String,
        revision: SessionId,
        dialog_id: SessionId,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppDialog {
    Mode(ModeContext),
    Shortcuts,
    Template {
        left: String,
        right: String,
    },
    TrashManifest {
        manifest_id: SessionId,
        operation_id: SessionId,
    },
    TrashConfirm {
        manifest_id: SessionId,
        operation_id: SessionId,
    },
    TrashExecuting {
        manifest_id: SessionId,
        operation_id: SessionId,
    },
    TrashResult {
        manifest_id: SessionId,
        operation_id: SessionId,
    },
    Recovery,
    History,
}

impl AppDialog {
    pub fn is_trash_stage(self_ref: &Self) -> bool {
        matches!(
            self_ref,
            Self::TrashManifest { .. }
                | Self::TrashConfirm { .. }
                | Self::TrashExecuting { .. }
                | Self::TrashResult { .. }
        )
    }

    /// 候选弹窗的标识是 `import_id`。当前模式弹窗和废纸篓弹窗用各自的 dialog / manifest id。
    pub fn dialog_id(&self) -> Option<SessionId> {
        match self {
            Self::Mode(ModeContext::Candidate { import_id }) => Some(*import_id),
            Self::Mode(ModeContext::Current { dialog_id, .. }) => Some(*dialog_id),
            Self::TrashManifest { manifest_id, .. }
            | Self::TrashConfirm { manifest_id, .. }
            | Self::TrashExecuting { manifest_id, .. }
            | Self::TrashResult { manifest_id, .. } => Some(*manifest_id),
            Self::Shortcuts | Self::Template { .. } | Self::Recovery | Self::History => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct SessionTokens {
    pub import_id: Option<SessionId>,
    pub request_id: Option<SessionId>,
    pub library_id: Option<String>,
    pub revision: Option<SessionId>,
    pub dialog_id: Option<SessionId>,
}

impl SessionTokens {
    pub fn accepts_import(&self, import_id: SessionId) -> bool {
        self.import_id == Some(import_id)
    }

    /// 分析回调四项都要在，并且和当前会话相同。缺一项或修订号变了都不接收。
    pub fn accepts_analysis(&self, request_id: SessionId, library_id: &str, revision: SessionId) -> bool {
        self.request_id == Some(request_id)
            && self.library_id.as_deref() == Some(library_id)
            && self.revision == Some(revision)
    }

    pub fn accepts_dialog(&self, dialog_id: SessionId) -> bool {
        self.dialog_id == Some(dialog_id)
    }

    /// 后台结果四项一起核对。`import_id` 两边都空也算同一阶段；一边有一边没有则拒绝。
    pub fn accepts_background(
        &self,
        import_id: Option<SessionId>,
        request_id: SessionId,
        library_id: &str,
        revision: SessionId,
    ) -> bool {
        self.import_id == import_id && self.accepts_analysis(request_id, library_id, revision)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tokens() -> SessionTokens {
        SessionTokens {
            import_id: Some(SessionId(1)),
            request_id: Some(SessionId(2)),
            library_id: Some("lib".to_string()),
            revision: Some(SessionId(3)),
            dialog_id: Some(SessionId(4)),
        }
    }

    #[test]
    fn routes_and_trash_dialogs_match_app_route() {
        let routes = [
            AppRoute::Home,
            AppRoute::Preview,
            AppRoute::Groups,
            AppRoute::Review,
            AppRoute::Buffer,
            AppRoute::Analysis,
            AppRoute::Failure,
        ];
        assert_eq!(routes.len(), 7);
        let dialogs = [
            AppDialog::TrashManifest {
                manifest_id: SessionId(8),
                operation_id: SessionId(9),
            },
            AppDialog::TrashConfirm {
                manifest_id: SessionId(8),
                operation_id: SessionId(9),
            },
            AppDialog::TrashExecuting {
                manifest_id: SessionId(8),
                operation_id: SessionId(9),
            },
            AppDialog::TrashResult {
                manifest_id: SessionId(8),
                operation_id: SessionId(9),
            },
        ];
        assert!(dialogs.iter().all(AppDialog::is_trash_stage));
        assert_eq!(dialogs[0].dialog_id(), Some(SessionId(8)));
        assert_eq!(
            AppDialog::Mode(ModeContext::Candidate {
                import_id: SessionId(1)
            })
            .dialog_id(),
            Some(SessionId(1))
        );
        assert!(AppDialog::Shortcuts.dialog_id().is_none());
    }

    #[test]
    fn stale_callback_cannot_replace_canvas_or_close_dialog() {
        let current = tokens();
        assert!(current.accepts_import(SessionId(1)));
        assert!(!current.accepts_import(SessionId(9)));
        assert!(current.accepts_analysis(SessionId(2), "lib", SessionId(3)));
        assert!(!current.accepts_analysis(SessionId(2), "lib", SessionId(30)));
        assert!(!current.accepts_analysis(SessionId(20), "lib", SessionId(3)));
        assert!(!current.accepts_analysis(SessionId(2), "other", SessionId(3)));
        assert!(current.accepts_dialog(SessionId(4)));
        assert!(!current.accepts_dialog(SessionId(40)));
        assert!(current.accepts_background(Some(SessionId(1)), SessionId(2), "lib", SessionId(3)));
        assert!(!current.accepts_background(None, SessionId(2), "lib", SessionId(3)));
        assert!(!current.accepts_background(Some(SessionId(9)), SessionId(2), "lib", SessionId(3)));

        let mut replaced = current.clone();
        replaced.dialog_id = Some(SessionId(40));
        replaced.revision = Some(SessionId(30));
        assert!(!replaced.accepts_dialog(SessionId(4)));
        assert!(!replaced.accepts_analysis(SessionId(2), "lib", SessionId(3)));
        assert!(replaced.accepts_dialog(SessionId(40)));
    }
}
