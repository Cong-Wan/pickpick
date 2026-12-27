// version: 1.0
// author: wilbur
// decription: 桥接错误码归类

//! 错误码 1–6。归类以 `similarityBridge.mm` 为准，不收成过窄的表。
//!
//! 裁定顺序：先采用已记录的致命码；致命码是 3 但 `inputChanges` 为空时改写成 6；
//! 否则用户取消为 1；否则用 deferred 码。

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeCode {
    /// 用户取消，或核心抛出 `analysisCancelled` 且没有更优先的致命码。不显示成失败。
    Cancelled = 1,
    /// `std::invalid_argument`，以及配置或清单在进入核心前就不合法（含非法的 `PICKPICK_CANDIDATE`）。
    InvalidInput = 2,
    /// 已确认的输入变化，且 `inputChanges` 非空。
    InputChanged = 3,
    /// `std::bad_alloc`，以及内存、句柄、显存额度不足。
    ResourceUnavailable = 4,
    /// `executeAnalysis` 里除 `invalid_argument` 与 `bad_alloc` 以外的 `std::exception`，
    /// 以及结果转换时 `computeFailedCount > 0`。不要把 5 只理解成照片对 computeFailed。
    ExecuteException = 5,
    /// 未知异常（`catch (...)`）、请求内容已释放、结果转换失败、其他未归类的 I/O。
    /// `verifyBatch` 里的 `std::exception` 和未知异常也记 6，不记 5。
    Unclassified = 6,
}

/// 致命码是 3 且没有输入变化记录时，改写成 6。其它码原样返回。
pub fn adjust_fatal(code: u8, has_input_changes: bool) -> u8 {
    if code == BridgeCode::InputChanged as u8 && !has_input_changes {
        BridgeCode::Unclassified as u8
    } else {
        code
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_match_bridge_and_empty_input_change_becomes_six() {
        assert_eq!(BridgeCode::Cancelled as u8, 1);
        assert_eq!(BridgeCode::InvalidInput as u8, 2);
        assert_eq!(BridgeCode::InputChanged as u8, 3);
        assert_eq!(BridgeCode::ResourceUnavailable as u8, 4);
        assert_eq!(BridgeCode::ExecuteException as u8, 5);
        assert_eq!(BridgeCode::Unclassified as u8, 6);

        assert_eq!(adjust_fatal(3, false), 6);
        assert_eq!(adjust_fatal(3, true), 3);
        assert_eq!(adjust_fatal(5, false), 5);
        assert_eq!(adjust_fatal(5, true), 5);
        assert_eq!(adjust_fatal(1, false), 1);
        assert_eq!(adjust_fatal(6, false), 6);
    }
}
