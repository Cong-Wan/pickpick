// version: 1.0
// author: wilbur
// decription: 资源上限常数

//! 与现行 `resourceCoordinator` / `imageBudget` 相同的上限。
//!
//! 分析 CPU 预算是 1536 MiB。框架方案里过时的 384 MiB 不能再当默认。

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BudgetLimits {
    pub decode_bytes: u64,
    pub thumbnail_bytes: u64,
    pub main_bytes: u64,
    pub visible_bytes: u64,
    pub decode_slots: u32,
    pub raw_slots: u32,
    pub decode_wait_keys: u32,
    pub analysis_bytes: u64,
}

impl BudgetLimits {
    pub const fn current() -> Self {
        Self {
            decode_bytes: 1280 << 20,
            thumbnail_bytes: 64 << 20,
            main_bytes: 1 << 30,
            visible_bytes: 1 << 30,
            decode_slots: 2,
            raw_slots: 1,
            decode_wait_keys: 32,
            analysis_bytes: 1536 << 20,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limits_match_current_coordinator_not_the_old_384_mib() {
        let budget = BudgetLimits::current();
        assert_eq!(budget.decode_bytes, 1280 << 20);
        assert_eq!(budget.thumbnail_bytes, 64 * 1024 * 1024);
        assert_eq!(budget.main_bytes, 1024 * 1024 * 1024);
        assert_eq!(budget.visible_bytes, 1 << 30);
        assert_eq!(budget.decode_slots, 2);
        assert_eq!(budget.raw_slots, 1);
        assert_eq!(budget.decode_wait_keys, 32);
        assert_eq!(budget.analysis_bytes, 1536 << 20);
        assert_ne!(budget.analysis_bytes, 384 << 20);
        assert_ne!(budget.decode_bytes, 384 << 20);
    }
}
