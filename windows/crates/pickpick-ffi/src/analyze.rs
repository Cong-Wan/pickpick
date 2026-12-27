// version: 1.0
// author: wilbur
// decription: 分析 C ABI 的链接状态

//! `native/bridge/c_api.h` 的 `pickpick_analyze_start` 还在 similarityCore 静态库里。
//! 这里不链接那份库，避免界面 crate 在 OpenCV 链失败时编不过。
//! 返回的码是 6，不是一份假的分组结果。

use pickpick_rules::BridgeCode;

pub const NATIVE_ANALYZE_LINKED: bool = false;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnalyzeStatus {
    pub linked: bool,
    pub code: u8,
    pub message: &'static str,
}

pub fn native_analyze_status() -> AnalyzeStatus {
    AnalyzeStatus {
        linked: NATIVE_ANALYZE_LINKED,
        code: BridgeCode::Unclassified as u8,
        message: "C ABI 未链入。native/bridge 的 pickpick_analyze_start 需要 similarityCore 与 OpenCV，当前界面进程没有链接这份静态库。窗口和选片状态机可以编译运行；真实图库的相似度分析会停在失败页，不把空结果当成分析成功。",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn analyze_abi_is_unlinked_and_reports_code_six() {
        let status = native_analyze_status();
        assert!(!status.linked);
        assert!(!NATIVE_ANALYZE_LINKED);
        assert_eq!(status.code, 6);
        assert!(status.message.contains("C ABI"));
        assert!(!status.message.contains("n(n-1)/2"));
    }
}
