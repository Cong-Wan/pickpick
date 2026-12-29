// version: 1.0
// author: wilbur
// decription: 平台错误与输入变化

//! 错误码沿用桥接 1–6。致命码 3 但没有输入变化记录时改写成 6。

use pickpick_rules::{adjust_fatal, BridgeCode};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InputChange {
    pub library_id: String,
    pub scope: ChangeScope,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChangeScope {
    Root,
    Source {
        photo_id: String,
        relative_name: String,
        content_version: u64,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PlatformError {
    pub code: u8,
    pub message: String,
    pub input_changes: Vec<InputChange>,
}

pub fn failure(code: u8, message: impl Into<String>) -> PlatformError {
    PlatformError {
        code,
        message: message.into(),
        input_changes: Vec::new(),
    }
}

/// 有变化记录才保持码 3。空记录按桥接规则改成 6。
pub fn input_changed(message: impl Into<String>, input_changes: Vec<InputChange>) -> PlatformError {
    let code = adjust_fatal(BridgeCode::InputChanged as u8, !input_changes.is_empty());
    PlatformError {
        code,
        message: message.into(),
        input_changes,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_input_change_becomes_code_six() {
        let bare = input_changed("输入已变化", Vec::new());
        assert_eq!(bare.code, BridgeCode::Unclassified as u8);
        assert!(bare.input_changes.is_empty());

        let recorded = input_changed(
            "输入已变化：根目录",
            vec![InputChange {
                library_id: "lib".to_string(),
                scope: ChangeScope::Root,
            }],
        );
        assert_eq!(recorded.code, BridgeCode::InputChanged as u8);
        assert_eq!(recorded.input_changes.len(), 1);
    }
}
